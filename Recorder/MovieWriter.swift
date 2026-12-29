import AVFoundation
import Foundation

/// Call from one serial capture queue. Both times are seconds from the same recording start.
/// The output path is published only after AVFoundation has written the MP4 index.
final class MovieWriter {
    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
    }

    private static let scale: CMTimeScale = 60_000
    private let destination: URL
    private let staging: URL
    private let width: Int
    private let height: Int
    private let frameDuration: CMTime
    private let writer: AVAssetWriter
    private let video: AVAssetWriterInput
    private let pool: CVPixelBufferPool
    private let audio: AVAssetWriterInput?
    private let audioFormat: CMAudioFormatDescription?
    private let audioRate: CMTimeScale
    private var videoPTS: CMTime?
    private var audioPTS: CMTime?
    private var audioEnd: CMTime?
    private var finishing = false

    /// audioSampleRate describes the incoming stereo S16LE stream. Pass nil for video only.
    init(url: URL, width: Int, height: Int, fps: Double, audioSampleRate: Int?) throws {
        guard url.isFileURL, url.pathExtension.lowercased() == "mp4" else {
            throw Failure("保存先にはローカルのMP4ファイルを指定してください。")
        }
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw Failure("保存先に同名のファイルがあります。")
        }
        guard (16...4096).contains(width), (16...4096).contains(height),
              width.isMultiple(of: 2), height.isMultiple(of: 2), (1...120).contains(fps) else {
            throw Failure("解像度またはフレームレートが不正です。")
        }
        self.width = width
        self.height = height
        self.frameDuration = CMTime(seconds: 1 / fps, preferredTimescale: Self.scale)
        destination = url
        staging = url.deletingLastPathComponent().appendingPathComponent(".nise-\(UUID().uuidString).mp4")
        writer = try AVAssetWriter(outputURL: staging, fileType: .mp4)
        writer.movieTimeScale = Self.scale
        // Keep earlier fragments readable after a crash during a long capture.
        writer.movieFragmentInterval = CMTime(value: 10, timescale: 1)
        let bitRate = min(24_000_000, max(4_000_000, Int(Double(width * height) * fps * 0.8)))
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoExpectedSourceFrameRateKey: fps,
                AVVideoAverageBitRateKey: bitRate,
                AVVideoMaxKeyFrameIntervalDurationKey: 2.0,
                AVVideoAllowFrameReorderingKey: false,
                AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel
            ] as [String: Any]
        ]
        guard writer.canApply(outputSettings: settings, forMediaType: .video) else {
            throw Failure("H.264の録画設定に対応していません。")
        }
        video = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        video.expectsMediaDataInRealTime = true
        video.mediaTimeScale = Self.scale
        guard writer.canAdd(video) else { throw Failure("映像トラックを追加できません。") }
        writer.add(video)

        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:] as [String: Any]
        ]
        var bufferPool: CVPixelBufferPool?
        guard CVPixelBufferPoolCreate(nil, nil, attributes as CFDictionary, &bufferPool) == kCVReturnSuccess,
              let bufferPool else { throw Failure("録画用の映像メモリを確保できません。") }
        pool = bufferPool

        if let rate = audioSampleRate {
            guard (8_000...192_000).contains(rate) else { throw Failure("音声のサンプルレートが不正です。") }
            audioRate = CMTimeScale(rate)
            let pcm = AudioStreamBasicDescription(
                mSampleRate: Double(rate), mFormatID: kAudioFormatLinearPCM,
                mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked,
                mBytesPerPacket: 4, mFramesPerPacket: 1, mBytesPerFrame: 4,
                mChannelsPerFrame: 2, mBitsPerChannel: 16, mReserved: 0
            )
            audioFormat = try CMAudioFormatDescription(audioStreamBasicDescription: pcm)
            let aac: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                AVNumberOfChannelsKey: 2, AVEncoderBitRateKey: 160_000
            ]
            guard writer.canApply(outputSettings: aac, forMediaType: .audio) else {
                throw Failure("AACの録音設定に対応していません。")
            }
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: aac, sourceFormatHint: audioFormat)
            input.expectsMediaDataInRealTime = true
            guard writer.canAdd(input) else { throw Failure("音声トラックを追加できません。") }
            writer.add(input)
            audio = input
        } else {
            audio = nil
            audioRate = 0
            audioFormat = nil
        }
        guard writer.startWriting() else {
            throw recordingError(writer.error ?? Failure("録画を開始できません。"))
        }
        do {
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: staging.path)
        } catch {
            writer.cancelWriting()
            throw recordingError(error)
        }
        writer.startSession(atSourceTime: .zero)
    }

    deinit {
        if !finishing, writer.status == .writing { writer.cancelWriting() }
        if writer.status == .failed,
           let attributes = try? FileManager.default.attributesOfItem(atPath: staging.path),
           (attributes[.size] as? NSNumber)?.int64Value == 0 {
            try? FileManager.default.removeItem(at: staging)
        }
    }

    // Only report a recovery location for a file that actually survived the failure.
    // A partially written MP4 may contain playable fragments, but playback is not guaranteed.
    private func recordingError(_ cause: Error) -> Error {
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: staging.path),
              attributes[.type] as? FileAttributeType == .typeRegular,
              let size = attributes[.size] as? NSNumber, size.int64Value > 0 else { return cause }
        let original = cause as NSError
        let message = writer.status == .completed
            ? "保存先に移動できません。完成した録画は次の場所にあります。"
            : "録画を完了できませんでした。書きかけのファイルが残っています。"
        return NSError(domain: original.domain, code: original.code, userInfo: [
            NSLocalizedDescriptionKey: "\(message)\n\(staging.path)\n\(original.localizedDescription)",
            NSFilePathErrorKey: staging.path, NSUnderlyingErrorKey: original
        ])
    }

    private func timestamp(_ time: Double, at scale: CMTimeScale, after previous: CMTime?) throws -> CMTime {
        guard !finishing else { throw Failure("録画を終了しています。") }
        guard time.isFinite, time >= 0 else { throw Failure("録画時刻が不正です。") }
        let pts = CMTime(seconds: time, preferredTimescale: scale)
        guard pts.isNumeric, pts.timescale == scale, previous.map({ pts > $0 }) ?? true else {
            throw Failure("録画時刻が重複または逆行しています。")
        }
        return pts
    }

    private func write(_ sample: CMSampleBuffer, to input: AVAssetWriterInput) throws {
        // Allow a short encoder stall, but never stall the USB consumer indefinitely.
        let deadline = DispatchTime.now() + .milliseconds(250)
        while writer.status == .writing && !input.isReadyForMoreMediaData {
            guard DispatchTime.now() < deadline else { throw Failure("録画の書き込みが追いつきません。") }
            Thread.sleep(forTimeInterval: 0.001)
        }
        guard writer.status == .writing, input.append(sample) else {
            let error = writer.error ?? Failure("録画データの書き込みに失敗しました。")
            throw writer.status == .writing ? error : recordingError(error)
        }
    }

    /// Tightly packed BGRA rows, top to bottom. A missing frame leaves a time gap.
    func appendVideo(_ bgra: Data, time: Double) throws {
        let pts = try timestamp(time, at: Self.scale, after: videoPTS)
        let stride = width * 4
        guard bgra.count == stride * height else { throw Failure("映像のバイト数が解像度と一致しません。") }
        var pixel: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &pixel) == kCVReturnSuccess, let pixel else {
            throw Failure("録画フレームのメモリを確保できません。")
        }
        try bgra.withUnsafeBytes { (bytes: UnsafeRawBufferPointer) in
            guard let source = bytes.baseAddress, CVPixelBufferLockBaseAddress(pixel, []) == kCVReturnSuccess else {
                throw Failure("録画フレームをロックできません。")
            }
            defer { CVPixelBufferUnlockBaseAddress(pixel, []) }
            let pitch = CVPixelBufferGetBytesPerRow(pixel)
            guard let target = CVPixelBufferGetBaseAddress(pixel), pitch >= stride else {
                throw Failure("映像メモリの配置が不正です。")
            }
            for row in 0..<height {
                memcpy(target + row * pitch, source + row * stride, stride)
            }
        }
        let timing = CMSampleTimingInfo(duration: frameDuration, presentationTimeStamp: pts, decodeTimeStamp: .invalid)
        let format = try CMVideoFormatDescription(imageBuffer: pixel)
        let sample = try CMSampleBuffer(imageBuffer: pixel, formatDescription: format, sampleTiming: timing)
        try write(sample, to: video)
        videoPTS = pts
    }

    /// time identifies the first stereo sample. AAC ignores gaps between PCM timestamps,
    /// so encode the corresponding silence to keep audio aligned after a USB interruption.
    func appendAudio(_ pcm: Data, time: Double) throws {
        guard let audio, let audioFormat else { throw Failure("音声トラックが有効になっていません。") }
        guard !pcm.isEmpty, pcm.count.isMultiple(of: 4) else { throw Failure("ステレオ音声の長さが不正です。") }
        let pts = try timestamp(time, at: audioRate, after: audioPTS)

        func appendBlock(_ block: CMBlockBuffer, at start: CMTime) throws {
            let count = block.dataLength / 4
            let timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: audioRate),
                                           presentationTimeStamp: start, decodeTimeStamp: .invalid)
            let sample = try CMSampleBuffer(dataBuffer: block, formatDescription: audioFormat,
                                            numSamples: count, sampleTimings: [timing], sampleSizes: [4])
            try write(sample, to: audio)
            audioEnd = start + CMTime(value: Int64(count), timescale: audioRate)
        }

        var start = pts
        if let end = audioEnd {
            let offset = pts.value - end.value
            guard offset >= -1 else { throw Failure("音声データの録音区間が重なっています。") }
            if abs(offset) <= 1 { start = end }
            let deadline = DispatchTime.now() + .milliseconds(250)
            while let cursor = audioEnd, cursor < start {
                guard DispatchTime.now() < deadline else { throw Failure("音声の欠落区間が長く、録画に追いつきません。") }
                let frames = min(start.value - cursor.value, 8192)
                let silence = try CMBlockBuffer(length: Int(frames) * 4)
                try silence.fillDataBytes(with: 0)
                try appendBlock(silence, at: cursor)
            }
        }
        let block = try CMBlockBuffer(length: pcm.count)
        try pcm.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        try appendBlock(block, at: start)
        audioPTS = pts
    }

    /// Invoke once, even after a bad input packet, to preserve the frames already accepted.
    /// The completion is always delivered asynchronously on the main queue.
    func finish(_ completion: @escaping (Result<URL, Error>) -> Void) {
        guard !finishing else {
            DispatchQueue.main.async { completion(.failure(Failure("録画終了の処理はすでに開始されています。"))) }
            return
        }
        finishing = true
        guard videoPTS != nil, writer.status == .writing else {
            let error = writer.error ?? Failure("録画できた映像がありません。")
            if writer.status == .writing { writer.cancelWriting() }
            let failure = recordingError(error)
            DispatchQueue.main.async { completion(.failure(failure)) }
            return
        }
        video.markAsFinished()
        audio?.markAsFinished()
        writer.finishWriting { [self] in
            let result = Result<URL, Error> {
                guard writer.status == .completed else {
                    throw recordingError(writer.error ?? Failure("MP4の保存を完了できませんでした。"))
                }
                do {
                    try FileManager.default.moveItem(at: staging, to: destination)
                } catch {
                    throw recordingError(error)
                }
                return destination
            }
            DispatchQueue.main.async { completion(result) }
        }
    }
}
