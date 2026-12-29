// From Recorder on macOS 13 or newer:
// swiftc -swift-version 5 -O MovieWriter.swift Tests/VerifyMovieWriter.swift -o verify-movie
// ./verify-movie
import AVFoundation
import Foundation

/// Synthetic color bars and alternating PCM impulses. No device or media files are needed.
@main
struct VerifyMovieWriter {
    struct TestError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    static func expect(_ test: Bool, _ label: String) throws {
        if !test { throw TestError(label) }
    }

    static func reject(_ label: String, _ body: () throws -> Void) throws {
        do { try body() } catch { return }
        throw TestError("Accepted invalid input: \(label)")
    }

    static func finish(_ writer: MovieWriter) async -> Result<URL, Error> {
        await withCheckedContinuation { continuation in
            writer.finish { continuation.resume(returning: $0) }
        }
    }

    static func bars(_ w: Int, _ h: Int) -> Data {
        var data = Data(count: w * h * 4)
        data.withUnsafeMutableBytes { raw in
            let pixels = raw.bindMemory(to: UInt32.self)
            for y in 0..<h {
                for x in 0..<w {
                    pixels[y*w+x] = y >= 240 ? 0xff00ff00 : (x < w/2 ? 0xffff0000 : 0xff0000ff)
                }
            }
        }
        return data
    }

    static func impulses(_ frames: Int) -> Data {
        var data = Data(count: frames * 4)
        data.withUnsafeMutableBytes { raw in
            let samples = raw.bindMemory(to: Int16.self)
            for i in stride(from: 0, to: frames, by: 64) { samples[2*i] = 16000 }
        }
        return data
    }

    static func verify(_ url: URL, _ w: Int, _ h: Int, _ times: [Double], _ audio: Bool) async throws {
        let asset = AVURLAsset(url: url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        try expect(tracks.count == 1, "Missing video")
        let dimensions = try await tracks[0].load(.naturalSize)
        try expect(dimensions == CGSize(width: w, height: h), "Dimensions \(dimensions)")
        let descriptions = try await tracks[0].load(.formatDescriptions)
        try expect(descriptions.first?.mediaSubType.rawValue == kCMVideoCodecType_H264, "Expected H.264")
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(track: tracks[0], outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
        ])
        reader.add(output)
        try expect(reader.startReading(), "Reader failed to start")
        var pts: [Double] = []
        while let sample = output.copyNextSampleBuffer() {
            pts.append(sample.presentationTimeStamp.seconds)
            if pts.count == 1 || pts.count == times.count {
                guard let pixel = sample.imageBuffer else { throw TestError("Missing pixels") }
                CVPixelBufferLockBaseAddress(pixel, .readOnly)
                defer { CVPixelBufferUnlockBaseAddress(pixel, .readOnly) }
                let data = CVPixelBufferGetBaseAddress(pixel)!.assumingMemoryBound(to: UInt8.self)
                let row = CVPixelBufferGetBytesPerRow(pixel)
                try expect(data[32*row + 4*32 + 2] > 210, "Left should be red")
                try expect(data[32*row + 4*(w-32)] > 210, "Right should be blue")
                if h > 240 { try expect(data[(h-32)*row + 4*32 + 1] > 210, "Bottom should be green") }
            }
        }
        try expect(reader.status == .completed && pts.count == times.count, "Decoded \(pts.count)/\(times.count)")
        for (read, written) in zip(pts, times) {
            try expect(abs(read-written) < 0.0001, "PTS \(read) vs \(written)")
        }
        let duration = try await tracks[0].load(.timeRange).duration.seconds
        try expect(abs(duration - times.last! - 1.0/60.0) < 0.001, "Video duration \(duration)")
        let audios = try await asset.loadTracks(withMediaType: .audio)
        try expect(audios.count == (audio ? 1 : 0), "Unexpected audio tracks")
        if audio {
            let formats = try await audios[0].load(.formatDescriptions)
            guard let format = formats.first, let desc = CMAudioFormatDescriptionGetStreamBasicDescription(format) else {
                throw TestError("Missing audio format")
            }
            try expect(desc.pointee.mFormatID == kAudioFormatMPEG4AAC &&
                       desc.pointee.mChannelsPerFrame == 2 && desc.pointee.mSampleRate == 48000, "AAC 48 kHz stereo")
            let audioDuration = try await audios[0].load(.timeRange).duration.seconds
            try expect(abs(audioDuration - duration) < 0.05, "Audio duration \(audioDuration) vs \(duration)")
            let ar = try AVAssetReader(asset: asset)
            let ao = AVAssetReaderTrackOutput(track: audios[0], outputSettings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsNonInterleaved: false
            ])
            ar.add(ao)
            try expect(ar.startReading(), "Audio reader failed")
            var left = 0, right = 0
            while let sample = ao.copyNextSampleBuffer(), let buffer = sample.dataBuffer {
                try buffer.withContiguousStorage { raw in
                    let samples = raw.bindMemory(to: Int16.self)
                    for i in stride(from: 0, to: samples.count, by: 2) {
                        left += abs(Int(samples[i]))
                        right += abs(Int(samples[i+1]))
                    }
                }
            }
            try expect(ar.status == .completed && left > 10000 && left > right * 10, "Audio decode or channel order")
        }
        print("PASS \(url.lastPathComponent) \(w)x\(h), \(pts.count) frames, \(duration) s, audio=\(audio)")
    }

    static func write(_ url: URL, _ w: Int, _ h: Int, _ rate: Int?, _ indices: [Int], gap: Range<Int> = 0..<0) async throws {
        let writer = try MovieWriter(url: url, width: w, height: h, fps: 60, audioSampleRate: rate)
        let bgra = bars(w, h)
        let times = indices.map { Double($0)/60.0 }
        for index in indices {
            try autoreleasepool {
                try writer.appendVideo(bgra, time: Double(index)/60)
                if let rate, !gap.contains(index) {
                    let start = index * rate / 60
                    let count = (index+1) * rate / 60 - start
                    try writer.appendAudio(impulses(count), time: Double(start)/Double(rate))
                }
            }
        }
        let saved = try await finish(writer).get()
        try expect(saved == url, "Unexpected output path")
        let attributes = try FileManager.default.attributesOfItem(atPath: saved.path)
        try expect(attributes[.posixPermissions] as? Int == 0o600, "Recording permissions")
        try await verify(saved, w, h, times, rate != nil)
        try reject("append after finish") { try writer.appendVideo(bgra, time: 5) }
        if case .success = await finish(writer) { throw TestError("Duplicate finish succeeded") }
    }

    static func main() async {
        do {
            try await run()
        } catch {
            print("FAIL \(error)")
            exit(1)
        }
    }

    static func run() async throws {
        let folder = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
            .appendingPathComponent(".test-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: folder) }
        let silent = folder.appendingPathComponent("single.mp4")
        try await write(silent, 400, 240, nil, [0])
        try await write(folder.appendingPathComponent("stereo.mp4"), 800, 240, 32728, Array(0..<120))
        try await write(folder.appendingPathComponent("stacked.mp4"), 400, 480, 48000, Array(0..<60))
        try await write(folder.appendingPathComponent("gap.mp4"), 402, 240, nil, [0, 1, 4, 7, 8])
        try await write(folder.appendingPathComponent("dropout.mp4"), 400, 240, 32768, Array(0..<120), gap: 30..<48)
        try await write(folder.appendingPathComponent("long.mp4"), 800, 240, 32728, Array(0..<660))
        try await write(folder.appendingPathComponent("both-eyes.mp4"), 800, 480, 44100, Array(0..<60))
        let invalid = folder.appendingPathComponent("invalid.mp4")
        func make(_ url: URL, _ width: Int = 400) throws -> MovieWriter {
            try MovieWriter(url: url, width: width, height: 240, fps: 60, audioSampleRate: 32768)
        }
        try reject("overwrite") { _ = try make(silent) }
        try reject("odd width") { _ = try make(invalid, 401) }
        let writer = try make(invalid)
        let frame = bars(400, 240)
        try reject("bad video") { try writer.appendVideo(Data(), time: 0) }
        try reject("negative") { try writer.appendVideo(frame, time: -1) }
        try reject("NaN") { try writer.appendVideo(frame, time: .nan) }
        try reject("bad PCM") { try writer.appendAudio(Data(count: 7), time: 0) }
        if case .success = await finish(writer) { throw TestError("Empty movie succeeded") }
        try expect(!FileManager.default.fileExists(atPath: invalid.path), "Empty movie leak")
        let recover = try MovieWriter(url: invalid, width: 400, height: 240, fps: 60, audioSampleRate: nil)
        try recover.appendVideo(frame, time: 0)
        try reject("duplicate PTS") { try recover.appendVideo(frame, time: 0) }
        try recover.appendVideo(frame, time: 1.0/60)
        try reject("reverse PTS") { try recover.appendVideo(frame, time: 0.001) }
        try await verify(try await finish(recover).get(), 400, 240, [0, 1.0/60], false)
        let race = folder.appendingPathComponent("race.mp4")
        let active = try make(race)
        try active.appendVideo(frame, time: 0)
        try active.appendAudio(impulses(540), time: 0)
        try reject("overlap PCM") { try active.appendAudio(impulses(540), time: 0.001) }
        let sentinel = Data("untouched".utf8)
        try sentinel.write(to: race, options: .withoutOverwriting)
        if case .success = await finish(active) { throw TestError("Concurrent file was overwritten") }
        try expect(try Data(contentsOf: race) == sentinel, "Modified concurrent file")
        print("PASS validation and recovery")
    }
}
