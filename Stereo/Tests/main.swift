import Foundation
import CoreGraphics
import ImageIO

let sample = Stereo.testFrame(310)
let modes: [(DisplayMode, Int, Int, String)] = [
    (.top, 400, 240, "上画面・左目"),
    (.bottom, 320, 240, "下画面"),
    (.both, 400, 480, "上下画面"),
    (.parallel, 800, 240, "平行法・左目が左"),
    (.cross, 800, 240, "交差法・右目が左"),
    (.anaglyph, 400, 240, "赤とシアン・赤レンズが左"),
    (.bothParallel, 800, 480, "上下画面と平行法"),
    (.bothAnaglyph, 400, 480, "上下画面と赤とシアン")
]
precondition(modes.count == DisplayMode.allCases.count)
let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? "Trial-\(UUID().uuidString)", isDirectory: true)
print("Images:", output.path)
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
var index = """
<!doctype html><html lang="ja"><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
<title>3DS画面合成の検証</title>
<style>body{font:16px/1.7 system-ui;color:#e7f1ff;background:#0d1526;margin:36px auto;max-width:850px;padding:0 16px}h1{font-size:24px}h2{font-size:17px;margin:32px 0 8px}p{color:#b6c7db}img{max-width:100%;height:auto}</style>
<h1>3DS画面合成の検証</h1>
<p>実機映像は未収録です。合成テスト用の図形を生成し、入力と出力を原寸で保存しました。画像はHTMLに埋め込んであります。番号はテスト開始を0としたフレーム数です。衛星は360フレームで1周します。</p>
"""
var fileNumber = 0
func save(_ name: String, label: String, frame: Int, data: Data, width: Int, height: Int = 240) {
    fileNumber += 1
    let filename = String(format: "%02d-", fileNumber) + name + ".png"
    let url = output.appendingPathComponent(filename)
    let bitmap = CGBitmapInfo(rawValue: CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue)
    let image = CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                        bytesPerRow: width * 4, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                        bitmapInfo: bitmap, provider: CGDataProvider(data: data as CFData)!,
                        decode: nil, shouldInterpolate: false, intent: .defaultIntent)!
    let dst = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, image, nil)
    precondition(CGImageDestinationFinalize(dst))
    let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
    let check = CGImageSourceCreateImageAtIndex(source, 0, nil)!
    precondition(check.width == width && check.height == height)
    let imageData = try! Data(contentsOf: url).base64EncodedString()
    index += "<h2>\(fileNumber). \(label)　\(width) × \(height)　#\(frame)</h2><img alt=\"\(label)\" src=\"data:image/png;base64,\(imageData)\">\n"
}

let black = Data(repeating: 0, count: 400 * 240 * 4)
let white = Data(repeating: 255, count: black.count)
var alphaOnly = black
for i in stride(from: 3, to: alphaOnly.count, by: 4) { alphaOnly[i] = 255 }
precondition(Stereo.difference(left: black, right: white) == 1)
precondition(Stereo.difference(left: alphaOnly, right: black) == 0)
precondition(Stereo.difference(left: black, right: black) == 0)
precondition(Stereo.difference(left: black, right: Data()) == 0)
let difference = Stereo.difference(left: sample.left, right: sample.right)
precondition(difference > 0 && difference < 1)
print("RGB mean absolute difference", difference)
save("input-L", label: "入力・左目", frame: 310, data: sample.left, width: 400)
save("input-R", label: "入力・右目", frame: 310, data: sample.right, width: 400)
save("input-B", label: "入力・下画面", frame: 310, data: sample.bottom, width: 320)
for (mode, w, h, label) in modes {
    let requiresRight = ![DisplayMode.top, .both, .bottom].contains(mode)
    let requiresBottom = h == 480 || mode == .bottom
    let missingRight = Stereo.compose(left: sample.left, right: nil, bottom: sample.bottom, mode: mode)
    let missingBottom = Stereo.compose(left: sample.left, right: sample.right, bottom: nil, mode: mode)
    precondition((missingRight == nil) == requiresRight, mode.rawValue)
    precondition((missingBottom == nil) == requiresBottom, mode.rawValue)
    for invalid in [Data(), sample.left.dropFirst(), sample.left + Data([0])] {
        precondition(Stereo.compose(left: invalid, right: sample.right, bottom: sample.bottom, mode: mode) == nil)
        if requiresRight { precondition(Stereo.compose(left: sample.left, right: invalid, bottom: sample.bottom, mode: mode) == nil) }
        if requiresBottom { precondition(Stereo.compose(left: sample.left, right: sample.right, bottom: invalid, mode: mode) == nil) }
    }
    let result = Stereo.compose(left: sample.left, right: sample.right, bottom: sample.bottom, mode: mode)!
    precondition(result.width == w && result.height == h && result.pixels.count == w * h * 4)
    // Independent byte-by-byte reference for the alignment, eye order and channel mapping.
    for y in 0..<h {
        for x in 0..<w {
            for channel in 0...3 {
                let value = result.pixels[(y * w + x) * 4 + channel]
                let expected: UInt8
                if y >= 240 || mode == .bottom {
                    let bx = mode == .bottom ? x : x % 400 - 40
                    if (0..<320).contains(bx) {
                        expected = sample.bottom[((y % 240) * 320 + bx) * 4 + channel]
                    } else { expected = channel == 3 ? 255 : 0 }
                } else {
                    let source = (y * 400 + x % 400) * 4 + channel
                    let right: Bool
                    switch mode {
                    case .parallel, .bothParallel: right = x >= 400
                    case .cross: right = x < 400
                    case .anaglyph, .bothAnaglyph: right = channel < 2
                    default: right = false
                    }
                    expected = (right ? sample.right : sample.left)[source]
                }
                precondition(value == expected, "\(mode) pixel \(x),\(y) channel \(channel)")
                if channel == 3 { precondition(value == 255, "alpha") }
            }
        }
    }
    let padded = Data([0]) + sample.left
    let sliced = Stereo.compose(left: padded.dropFirst(), right: sample.right, bottom: sample.bottom, mode: mode)!
    precondition(sliced.pixels == result.pixels)
    save(mode.rawValue, label: label, frame: 310, data: result.pixels, width: w, height: h)
    print("PASS", mode.rawValue, w, h)
}
for i in [0, 90, 270, 309, 310, 311] {
    let s = Stereo.testFrame(i)
    let pair = Stereo.compose(left: s.left, right: s.right, bottom: s.bottom, mode: .bothParallel)!
    save("phase-\(i)", label: "衛星の位置と左右の視差", frame: i, data: pair.pixels, width: pair.width, height: pair.height)
}
// At the nearest point in the orbit, the moon's opaque center must move only in x.
let near = Stereo.testFrame(270)
for y in 149...157 {
    for x in 202...210 {
        let i = (y * 400 + x) * 4
        precondition(near.left[(i + 40)..<(i + 44)] == near.right[i..<(i + 4)])
    }
}
print("PASS horizontal disparity 10px")
let start = DispatchTime.now().uptimeNanoseconds
var checksum = 0
for i in 0..<120 {
    let s = Stereo.testFrame(i)
    let pair = Stereo.compose(left: s.left, right: s.right, bottom: s.bottom, mode: .bothParallel)!
    checksum += Int(pair.pixels[40]) + Int(Stereo.difference(left: s.left, right: s.right) * 10000)
}
let ms = Double(DispatchTime.now().uptimeNanoseconds - start) / 120e6
print("120 frames, test pattern + difference + bothParallel ms/frame:", ms, "check", checksum)
try (index + "</html>").write(to: output.appendingPathComponent("index.html"), atomically: true, encoding: .utf8)
