import AppKit
import CoreGraphics
import Darwin
import Foundation

struct Packet {
    let left: Data, right: Data?, lower: Data?
    let audio: Data, rate: Int
    let number: UInt32
    static func read(_ fd: Int32) throws -> Packet? {
        func block(_ count: Int) throws -> Data? {
            guard count > 0 else { return Data() }
            var result = Data(count: count)
            let bytes = try result.withUnsafeMutableBytes {
                (buffer: UnsafeMutableRawBufferPointer) throws -> Int in
                var i = 0
                while i < count {
                    let n = Darwin.read(fd, buffer.baseAddress!.advanced(by: i), count - i)
                    if n == 0 { break }
                    if n < 0 {
                        if errno == EINTR { continue }
                        throw Failure.io
                    }
                    i += n
                }
                return i
            }
            if bytes == 0 { return nil }
            if bytes != count { throw Failure.io }
            return result
        }
        func body(_ size: Int) throws -> Data {
            guard let bytes = try block(size) else { throw Failure.io }
            return bytes
        }
        guard let header = try block(32) else { return nil }
        let h: [UInt32] = header.withUnsafeBytes { bytes in
            (0..<8).map {
                UInt32(littleEndian: bytes.loadUnaligned(fromByteOffset: $0 * 4, as: UInt32.self))
            }
        }
        guard h[0] == 0x3344_534E, h[1] == 1, h[2] & 1 == 1, h[2] <= 7, h[3] <= 262144, h[3] % 4 == 0,
            h[3] == 0 || (8000...192000).contains(h[4])
        else { throw Failure.format }
        return try Packet(
            left: body(400 * 240 * 4), right: h[2] & 2 == 0 ? nil : body(400 * 240 * 4),
            lower: h[2] & 4 == 0 ? nil : body(320 * 240 * 4), audio: body(Int(h[3])), rate: Int(h[4]),
            number: h[5])
    }
    enum Failure: Error { case io, format }
}
struct FrameView {
    var image: CGImage
    var mode: DisplayMode
    var count: Int
    var fps: Double
    var eyes: Bool
    var different: Bool
    var lower: Bool
    var hz: Int
    var signal: Bool
    var seconds: Double
}

enum CaptureEvent {
    case frame(FrameView)
    case waiting(Int)
    case closed(Int)
    case saving
    case writing(Bool)
    case saved(URL)
    case failed(String)
}

func clockNow() -> Double { ProcessInfo.processInfo.systemUptime }

final class Camera {
    // All mutable capture/encoder state lives on engine. A read in flight may block without blocking Stop.
    private let engine = DispatchQueue(label: "jp.ikameshi.nise.frames", qos: .userInitiated)
    private let reader = DispatchQueue(label: "jp.ikameshi.nise.usb", qos: .userInitiated)
    private let preview = DispatchSemaphore(value: 1)
    private let space = CGColorSpaceCreateDeviceRGB()
    private let caps = CGBitmapInfo.byteOrder32Little.union(
        CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue))
    private var source: Process?
    private var demoTimer: DispatchSourceTimer?
    private var retryTimer: DispatchSourceTimer?
    private var usbURL: URL?
    private var secretKey: String?
    private var useStereo = true
    private var timedOut = false
    private var waitingReconnect = false
    private var mode: DisplayMode = .both
    private var writer: MovieWriter?
    private var requested: URL?
    private var recordMode: DisplayMode?
    private var recordStart: Double = 0, lastTime: Double = 0
    private var recordedSamples: Int64 = 0
    private var recordingRate: Int = 0
    private var finishing = false
    private var total = 0, chunk = 0, sampleAt = 0.0, fps = 0.0
    private var different = false, signalAt = 0.0
    private var lastAudioAt = 0.0
    private var lastRate = 0
    private var lastFrame = 0.0
    private var stopping = false
    private var endWait: [() -> Void] = []
    private var handler: (CaptureEvent) -> Void
    init(_ action: @escaping (CaptureEvent) -> Void) { handler = action }
    private func emit(_ event: CaptureEvent) {
        DispatchQueue.main.async { self.handler(event) }
    }
    private func reset() {
        total = 0
        chunk = 0
        fps = 0
        sampleAt = clockNow()
        lastFrame = sampleAt
        different = false
        signalAt = 0
        lastAudioAt = 0
        lastRate = 0
        stopping = false
    }
    private var isRecordingActive: Bool { writer != nil || requested != nil }
    func start(usb: URL, secret: String, stereo: Bool) {
        engine.async {
            guard !self.finishing, self.source == nil && self.demoTimer == nil else { return }
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.usbURL = usb
            self.secretKey = secret
            self.useStereo = stereo
            self.launchUSB()
        }
    }
    private func launchUSB() {
        guard !finishing, !stopping, source == nil, demoTimer == nil,
            let usb = usbURL, let secret = secretKey
        else { return }
        reset()
        timedOut = false
        let p = Process()
        let input = Pipe()
        let output = Pipe()
        p.executableURL = usb
        p.arguments = ["--model", "old", useStereo ? "--3d" : "--2d"]
        p.standardInput = input
        p.standardOutput = output
        p.standardError = FileHandle.nullDevice
        p.environment = ["PATH": "/usr/bin:/bin", "LANG": "en_US.UTF-8"]
        do {
            try p.run()
        } catch {
            if isRecordingActive {
                waitingReconnect = true
                emit(.waiting(8))
                scheduleReconnect()
            } else {
                usbURL = nil
                secretKey = nil
                emit(.closed(8))
            }
            return
        }
        waitingReconnect = false
        source = p
        do { try input.fileHandleForWriting.write(contentsOf: Data((secret + "\n").utf8)) } catch {
            if p.isRunning { p.terminate() }
        }
        try? input.fileHandleForWriting.close()
        reader.async {
            let h = output.fileHandleForReading
            // Continue draining USB while the hardware encoder starts. Limit retained frames.
            let slots = DispatchSemaphore(value: 12)
            var malformed = false
            do {
                while let packet = try Packet.read(h.fileDescriptor) {
                    let now = clockNow()
                    slots.wait()
                    self.engine.async {
                        defer { slots.signal() }
                        autoreleasepool { if !self.stopping { self.accept(packet, now) } }
                    }
                }
            } catch {
                malformed = true
                if p.isRunning { p.terminate() }
            }
            try? h.close()
            p.waitUntilExit()
            self.engine.async {
                let reason = malformed ? 7 : (self.timedOut ? 6 : Int(p.terminationStatus))
                self.source = nil
                self.timedOut = false
                if !self.stopping && self.isRecordingActive && reason != 0 && reason != 5
                    && self.usbURL != nil && self.secretKey != nil
                {
                    self.waitingReconnect = true
                    self.emit(.waiting(reason))
                    self.scheduleReconnect()
                    return
                }
                self.waitingReconnect = false
                self.usbURL = nil
                self.secretKey = nil
                self.commit()
                self.emit(.closed(self.stopping ? 0 : reason))
                self.completeIfReady()
            }
        }
        watch(p)
    }
    private func scheduleReconnect() {
        retryTimer?.cancel()
        let timer = DispatchSource.makeTimerSource(queue: engine)
        timer.schedule(deadline: .now() + 1.0)
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            self.retryTimer = nil
            self.launchUSB()
        }
        retryTimer = timer
        timer.resume()
    }
    private func watch(_ target: Process) {
        engine.asyncAfter(deadline: .now() + 1) {
            guard self.source === target, target.isRunning, !self.stopping else { return }
            if clockNow() - self.lastFrame > (self.total > 0 ? 5 : 24) {
                self.timedOut = true
                self.end(target)
                return
            }
            self.watch(target)
        }
    }
    private func end(_ p: Process) {
        guard p.isRunning else { return }
        p.terminate()
        engine.asyncAfter(deadline: .now() + 3) {
            if self.source === p && p.isRunning { Darwin.kill(p.processIdentifier, SIGKILL) }
        }
    }
    func demo() {
        engine.async {
            guard !self.finishing, self.source == nil, self.demoTimer == nil else { return }
            self.reset()
            let task = DispatchSource.makeTimerSource(queue: self.engine)
            self.demoTimer = task
            task.schedule(deadline: .now(), repeating: .nanoseconds(16_666_667), leeway: .milliseconds(1))
            task.setEventHandler { [weak s = self] in
                guard let s = s, s.demoTimer != nil else { return }
                autoreleasepool {
                    let f = Stereo.testFrame(s.total)
                    s.accept(
                        Packet(
                            left: f.left, right: f.right, lower: f.bottom, audio: Data(), rate: 0,
                            number: UInt32(truncatingIfNeeded: s.total)), clockNow())
                }
            }
            task.resume()
        }
    }
    func stop(then: (() -> Void)? = nil) {
        engine.async {
            if let then { self.endWait.append(then) }
            self.stopping = true
            let wasWaiting = self.waitingReconnect
            self.waitingReconnect = false
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.usbURL = nil
            self.secretKey = nil
            self.commit()
            if let demo = self.demoTimer {
                demo.cancel()
                self.demoTimer = nil
                self.emit(.closed(0))
            } else if wasWaiting && self.source == nil {
                self.emit(.closed(0))
            }
            if let p = self.source { self.end(p) }
            self.completeIfReady()
        }
    }
    private func completeIfReady() {
        if source == nil && demoTimer == nil && retryTimer == nil && !finishing {
            let all = endWait
            endWait.removeAll()
            DispatchQueue.main.async { all.forEach { $0() } }
        }
    }
    func select(_ mode: DisplayMode) {
        engine.async { if self.recordMode == nil { self.mode = mode } }
    }
    func record(to url: URL) {
        engine.async {
            guard !self.stopping, !self.finishing, self.recordMode == nil,
                self.source != nil || self.demoTimer != nil
            else {
                self.emit(.failed("接続が切れました。"))
                return
            }
            self.requested = url
            self.recordMode = self.mode
        }
    }
    func finish() {
        engine.async {
            let wasWaiting = self.waitingReconnect
            self.waitingReconnect = false
            self.retryTimer?.cancel()
            self.retryTimer = nil
            self.commit(closeAfter: wasWaiting && self.source == nil)
        }
    }
    private func commit(_ problem: String? = nil, closeAfter: Bool = false) {
        guard !finishing else { return }
        let cancelled = requested != nil
        requested = nil
        recordMode = nil
        guard let w = writer else {
            if let problem {
                emit(.failed(problem))
            } else if cancelled {
                emit(.failed("最初のコマを受け取る前に終了しました。"))
            } else {
                emit(.writing(false))
            }
            if closeAfter {
                usbURL = nil
                secretKey = nil
                emit(.closed(0))
                completeIfReady()
            }
            return
        }
        writer = nil
        finishing = true
        emit(.saving)
        w.finish { result in
            self.engine.async {
                self.finishing = false
                switch result {
                case .success(let url): self.emit(.saved(url))
                case .failure(let err): self.emit(.failed(err.localizedDescription))
                }
                if let problem { self.emit(.failed(problem)) }
                if closeAfter && !self.stopping && self.source == nil && self.demoTimer == nil {
                    self.usbURL = nil
                    self.secretKey = nil
                    self.emit(.closed(0))
                }
                self.completeIfReady()
            }
        }
    }
    private func accept(_ packet: Packet, _ tick: Double) {
        total += 1
        chunk += 1
        lastFrame = tick
        if tick - sampleAt >= 0.55 {
            fps = Double(chunk) / (tick - sampleAt)
            chunk = 0
            sampleAt = tick
        }
        if let r = packet.right {
            if total % 12 == 1 { different = Stereo.difference(left: packet.left, right: r) > 0.00001 }
        } else {
            different = false
        }
        if !packet.audio.isEmpty {
            lastAudioAt = tick
            lastRate = packet.rate
            if total % 5 == 1 && packet.audio.contains(where: { $0 != 0 }) { signalAt = tick }
        }
        let chosen = recordMode ?? mode
        var actual = chosen
        var picture = Stereo.compose(
            left: packet.left, right: packet.right, bottom: packet.lower, mode: chosen)
        if picture == nil {
            if recordMode != nil { commit("必要な画面の入力が途切れたため、録画を止めました。") }
            actual = packet.lower != nil ? .both : .top
            picture = Stereo.compose(
                left: packet.left, right: packet.right, bottom: packet.lower, mode: actual)
        }
        guard let frame = picture else { return }
        let hz = packet.rate > 0 ? packet.rate : (tick - lastAudioAt < 1.0 ? lastRate : 0)
        do {
            if let dest = requested {
                requested = nil
                writer = try MovieWriter(
                    url: dest, width: frame.width, height: frame.height,
                    fps: fps < 5 ? 60 : min(60, max(15, fps.rounded())), audioSampleRate: hz > 0 ? hz : nil)
                recordedSamples = 0
                recordingRate = hz
                recordStart = tick
                lastTime = -1
                emit(.writing(true))
            }
            if let active = writer {
                // The board supplies PCM with each picture. USB arrival times jitter,
                // especially while the encoder starts. Every stereo sample anchors both tracks.
                if recordingRate > 0 {
                    guard packet.rate == 0 || packet.rate == recordingRate else {
                        throw Packet.Failure.format
                    }
                    let pts = Double(recordedSamples) / Double(recordingRate)
                    let nominal = max(1, Int((Double(recordingRate) / 59.83).rounded()))
                    let missing = packet.audio.isEmpty
                    let pcm = missing ? Data(count: nominal * 4) : packet.audio
                    try active.appendVideo(frame.pixels, time: pts)
                    try active.appendAudio(pcm, time: pts)
                    recordedSamples += Int64(pcm.count / 4)
                    lastTime = pts
                } else {
                    let elapsed = max(lastTime + 0.0001, tick - recordStart)
                    try active.appendVideo(frame.pixels, time: elapsed)
                    lastTime = elapsed
                }
            }
        } catch { commit(error.localizedDescription) }
        guard preview.wait(timeout: .now()) == .success else { return }
        guard let provider = CGDataProvider(data: frame.pixels as CFData),
            let image = CGImage(
                width: frame.width, height: frame.height, bitsPerComponent: 8, bitsPerPixel: 32,
                bytesPerRow: frame.width * 4, space: space, bitmapInfo: caps, provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else {
            preview.signal()
            return
        }
        let view = FrameView(
            image: image, mode: actual, count: total, fps: fps, eyes: packet.right != nil,
            different: different, lower: packet.lower != nil, hz: hz, signal: tick - signalAt < 0.6,
            seconds: writer == nil ? 0 : max(0, lastTime))
        DispatchQueue.main.async {
            self.handler(.frame(view))
            self.preview.signal()
        }
    }
}
