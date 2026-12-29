// Generate AppIcon.icns and Preview.png in the current build directory.
// All artwork is constructed from paths. No app, window or source asset is required.
import Foundation
import CoreGraphics
import ImageIO

let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath, isDirectory: true)
let rgbSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ hex: Int, _ opacity: CGFloat = 1) -> CGColor {
    CGColor(colorSpace: rgbSpace, components: [
        CGFloat(hex >> 16) / 255, CGFloat((hex >> 8) & 255) / 255,
        CGFloat(hex & 255) / 255, opacity
    ])!
}
func frame(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: w, height: h),
           cornerWidth: r, cornerHeight: r, transform: nil)
}
func icon(_ pixels: Int) -> CGImage {
    let c = CGContext(data: nil, width: pixels, height: pixels, bitsPerComponent: 8,
                      bytesPerRow: pixels * 4, space: rgbSpace,
                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(pixels) / 1024
    c.scaleBy(x: scale, y: scale)
    let small = pixels <= 32

    func fill(_ path: CGPath, _ high: Int, _ low: Int, glow: CGColor? = nil, blur: CGFloat = 0, y: CGFloat = 0) {
        let box = path.boundingBoxOfPath
        if let glow {
            c.saveGState()
            c.setShadow(offset: CGSize(width: 0, height: -y * scale), blur: blur * scale, color: glow)
            c.addPath(path)
            c.setFillColor(color(low))
            c.fillPath()
            c.restoreGState()
        }
        c.saveGState()
        c.addPath(path)
        c.clip()
        let gradient = CGGradient(colorsSpace: rgbSpace, colors: [color(high), color(low)] as CFArray, locations: nil)!
        c.drawLinearGradient(gradient, start: CGPoint(x: box.midX, y: box.maxY),
                             end: CGPoint(x: box.midX, y: box.minY), options: [])
        c.restoreGState()
    }

    // The corner splines flatten gradually where they meet the straight sides.
    func body(_ inset: CGFloat) -> CGPath {
        let r = 416 - inset
        let path = CGMutablePath()
        path.move(to: CGPoint(x: 0, y: r))
        for i in 0..<4 {
            let quarter = CGAffineTransform(rotationAngle: -CGFloat(i) * .pi / 2)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: r * x, y: r * y).applying(quarter)
            }
            path.addLine(to: point(0.39, 1))
            path.addCurve(to: point(0.876, 0.876), control1: point(0.645, 1), control2: point(0.775, 0.977))
            path.addCurve(to: point(1, 0.39), control1: point(0.977, 0.775), control2: point(1, 0.645))
            path.addLine(to: point(1, 0))
        }
        path.closeSubpath()
        var translate = CGAffineTransform(translationX: 512, y: 512)
        return path.copy(using: &translate)!
    }
    fill(body(0), 0x45637d, 0x080f21, glow: color(0x050818, 0.38), blur: 25, y: 12)
    fill(body(5), 0x1d3451, 0x080e22)

    // A rear screen, a slightly displaced front screen and one recording lamp.
    if small {
        fill(frame(320, 384, 512, 384, 96), 0xff8577, 0xff3d52)
        fill(frame(384, 448, 384, 256, 40), 0x35263f, 0x162139)
        fill(frame(192, 256, 512, 384, 96), 0x91ffec, 0x13d7e8)
        fill(frame(256, 320, 384, 256, 40), 0x0d2239, 0x07152a)
    } else {
        fill(frame(321, 365, 524, 404, 102), 0xff897a, 0xff3656, glow: color(0xff3656, 0.18), blur: 44)
        fill(frame(379, 423, 408, 288, 46), 0x35263f, 0x162139)
        fill(frame(214, 255, 524, 404, 102), 0x96fff1, 0x0acde5, glow: color(0x04132c, 0.78), blur: 29, y: 12)
        fill(frame(272, 313, 408, 288, 46), 0x0e2039, 0x13314a)
    }
    let center = small ? CGPoint(x: 448, y: 448) : CGPoint(x: 476, y: 457)
    let radius: CGFloat = small ? 78 : 77
    let dot = CGPath(ellipseIn: CGRect(x: center.x - radius, y: center.y - radius,
                                        width: 2 * radius, height: 2 * radius), transform: nil)
    fill(dot, 0xff8871, 0xff344e, glow: color(0xff5057, 0.40), blur: 28)
    return c.makeImage()!
}

func png(_ image: CGImage) throws -> Data {
    let data = NSMutableData()
    let dst = CGImageDestinationCreateWithData(data, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(dst, image, nil)
    guard CGImageDestinationFinalize(dst) else { throw CocoaError(.fileWriteUnknown) }
    return data as Data
}

// Modern ICNS contains tagged PNG chunks. Both the file header and individual
// chunks use a 4-byte code and a big-endian length that includes the header.
func chunk(_ tag: String, _ payload: Data) -> Data {
    var size = UInt32(payload.count + 8).bigEndian
    var data = Data(tag.utf8)
    withUnsafeBytes(of: &size) { data.append(contentsOf: $0) }
    data.append(payload)
    return data
}
let representations = [("icp4", 16), ("icp5", 32), ("ic07", 128), ("ic08", 256), ("ic09", 512),
                       ("ic11", 32), ("ic12", 64), ("ic13", 256), ("ic14", 512), ("ic10", 1024)]
var body = Data()
for (tag, pixels) in representations {
    let bitmap = try png(icon(pixels))
    body.append(chunk(tag, bitmap))
    if tag == "ic09" { try bitmap.write(to: root.appendingPathComponent("Preview.png"), options: .atomic) }
}
let output = root.appendingPathComponent("AppIcon.icns")
try chunk("icns", body).write(to: output, options: .atomic)
guard let source = CGImageSourceCreateWithURL(output as CFURL, nil) else {
    throw CocoaError(.fileReadCorruptFile)
}
let sizes = (0..<CGImageSourceGetCount(source)).compactMap { index -> Int? in
    guard let image = CGImageSourceCreateImageAtIndex(source, index, nil), image.width == image.height else { return nil }
    return image.width
}
print("ICNS:", sizes.sorted())
guard sizes.sorted() == representations.map({ $0.1 }).sorted() else {
    throw CocoaError(.fileReadCorruptFile)
}
