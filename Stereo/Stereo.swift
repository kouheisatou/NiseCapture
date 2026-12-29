import Foundation
import CoreGraphics
import CoreText

enum DisplayMode: String, CaseIterable {
    case both, top, bottom, parallel, cross, anaglyph, bothParallel, bothAnaglyph
}

enum Stereo {
    private static let topWidth = 400, lowerWidth = 320, rows = 240
    private static let topBytes = topWidth * rows * 4
    private static let lowerBytes = lowerWidth * rows * 4

    /// Packed BGRA, first row at the top. A missing view is never duplicated as a second eye.
    static func compose(left: Data, right: Data?, bottom: Data?, mode: DisplayMode)
        -> (pixels: Data, width: Int, height: Int)? {
        guard left.count == topBytes else { return nil }
        let pair = mode == .parallel || mode == .cross || mode == .bothParallel
        let filtered = mode == .anaglyph || mode == .bothAnaglyph
        let stacked = mode == .both || mode == .bothParallel || mode == .bothAnaglyph
        if mode == .top { return (left, topWidth, rows) }
        if mode == .bottom {
            guard let bottom, bottom.count == lowerBytes else { return nil }
            return (bottom, lowerWidth, rows)
        }
        if (pair || filtered) && right?.count != topBytes { return nil }
        if stacked && bottom?.count != lowerBytes { return nil }

        let width = topWidth * (pair ? 2 : 1)
        let height = rows * (stacked ? 2 : 1)
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            let dst = out.baseAddress!
            let stride = width * 4
            if pair, let right {
                let first = mode == .cross ? right : left
                let second = mode == .cross ? left : right
                first.withUnsafeBytes { a in
                    second.withUnsafeBytes { b in
                        let line = topWidth * 4
                        for y in 0..<rows {
                            memcpy(dst + y * stride, a.baseAddress! + y * line, line)
                            memcpy(dst + y * stride + line, b.baseAddress! + y * line, line)
                        }
                    }
                }
            } else if filtered, let right {
                // Red lens on the left, cyan lens on the right.
                left.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
                    right.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                        for i in Swift.stride(from: 0, to: topBytes, by: 4) {
                            out[i] = b[i]
                            out[i + 1] = b[i + 1]
                            out[i + 2] = a[i + 2]
                            out[i + 3] = 255
                        }
                    }
                }
            } else {
                left.copyBytes(to: out, count: topBytes)
            }
            if stacked, let bottom {
                // Duplicate only the 2D lower screen, centered with opaque black side bars.
                let pad = (topWidth - lowerWidth) * 2
                bottom.withUnsafeBytes { lower in
                    for y in 0..<rows {
                        let row = dst + (rows + y) * stride
                        memcpy(row + pad, lower.baseAddress! + y * lowerWidth * 4, lowerWidth * 4)
                        for p in Swift.stride(from: 3, to: pad, by: 4) {
                            row.storeBytes(of: UInt8.max, toByteOffset: p, as: UInt8.self)
                            row.storeBytes(of: UInt8.max, toByteOffset: topWidth * 4 - pad + p, as: UInt8.self)
                        }
                        if pair { memcpy(row + topWidth * 4, row, topWidth * 4) }
                    }
                }
            }
        }
        return (pixels, width, height)
    }

    /// Mean absolute RGB difference, ignoring the alpha byte. A difference does not prove depth.
    static func difference(left: Data, right: Data) -> Double {
        guard left.count == topBytes, right.count == topBytes else { return 0 }
        if left == right { return 0 }
        var sum = 0
        left.withUnsafeBytes { (a: UnsafeRawBufferPointer) in
            right.withUnsafeBytes { (b: UnsafeRawBufferPointer) in
                for i in stride(from: 0, to: topBytes, by: 4) {
                    sum += abs(Int(a[i]) - Int(b[i]))
                    sum += abs(Int(a[i+1]) - Int(b[i+1]))
                    sum += abs(Int(a[i+2]) - Int(b[i+2]))
                }
            }
        }
        return Double(sum) / Double(topWidth * rows * 3 * 255)
    }
}

// Synthetic diagnostic clip. The stars sit behind the screen, the rings cross its
// plane and the orbiting point alternates between positive and negative parallax.
extension Stereo {
    static func testFrame(_ frame: Int) -> (left: Data, right: Data, bottom: Data) {
        let phase = CGFloat(frame % 360) * .pi / 180
        func upper(_ eye: CGFloat) -> Data {
            pattern(width: topWidth) { c in
                gradient(c, [0x0a1024, 0x202856, 0x364776], from: CGPoint(x: 0, y: 240), to: .zero)
                for n in 1...96 {
                    let x = CGFloat((n * 131 + 37) % topWidth) - eye * 2
                    let y = CGFloat((n * n * 41 + n * 71 + 9) % 192) + 24
                    let size: CGFloat = (n % 7 == 0) ? 2 : 1
                    c.setFillColor(rgb(0xaedcff, n % 3 == 0 ? 0.88 : 0.40))
                    c.fill(CGRect(x: x, y: y, width: size, height: size))
                }
                c.saveGState()
                c.translateBy(x: 200, y: 120)
                // Orthographic projection of a tilted orbit. Apply disparity in display
                // coordinates, so the two eyes always agree on the vertical position.
                let tilt = CGFloat.pi / 10
                func orbit(_ r: CGFloat, _ parallax: CGFloat) -> CGAffineTransform {
                    CGAffineTransform(a: r * cos(tilt), b: r * sin(tilt),
                                      c: -r / 4 * sin(tilt) - eye * parallax,
                                      d: r / 4 * cos(tilt), tx: 0, ty: 0)
                }
                func ring(radius: CGFloat, weight: CGFloat, shift: CGFloat, front: Bool) {
                    let path = CGMutablePath()
                    path.addArc(center: .zero, radius: 1,
                                startAngle: front ? .pi : 0, endAngle: front ? 2 * .pi : .pi,
                                clockwise: false, transform: orbit(radius, shift))
                    c.setLineWidth(weight)
                    c.addPath(path)
                    c.strokePath()
                }
                func belts(front: Bool) {
                    c.setStrokeColor(rgb(0xffe8bb, front ? 0.92 : 0.45))
                    ring(radius: 101, weight: 5, shift: 2, front: front)
                    ring(radius: 110, weight: 2, shift: 2, front: front)
                }
                c.setStrokeColor(rgb(0x9bb3ff, 0.38))
                for r: CGFloat in [124, 143, 158] {
                    for front in [false, true] {
                        ring(radius: r, weight: 1, shift: 5, front: front)
                    }
                }
                let depth = -sin(phase)
                func moon() {
                    let point = CGPoint(x: cos(phase), y: sin(phase)).applying(orbit(143, 5))
                    ball(c, center: point, radius: 11 + 3 * depth, colors: [0xfffde6, 0xffc476, 0xe56251])
                }
                if depth <= 0 { moon() }
                belts(front: false)
                ball(c, center: .zero, radius: 62, colors: [0xf1fff4, 0x45cabb, 0x17418c])
                belts(front: true)
                if depth > 0 { moon() }
                c.restoreGState()
                title(c, "STEREO TEST", 16, 215)
                title(c, "400 × 240", 315, 215)
                title(c, String(format: "FRAME   %06d", frame % 1_000_000), 16, 15)
                for k in 0..<12 {
                    c.setFillColor(rgb(k == (frame / 5) % 12 ? 0xffcd85 : 0x7290bf))
                    c.fill(CGRect(x: 292 + 8 * k, y: 15, width: 5, height: 7))
                }
            }
        }
        let lower = pattern(width: lowerWidth) { c in
            c.setFillColor(rgb(0x0a1024))
            c.fill(CGRect(x: 0, y: 0, width: lowerWidth, height: rows))
            title(c, "LOWER TEST", 16, 215)
            title(c, "320 × 240", 235, 215)
            c.setFillColor(rgb(0x273653))
            for x in 0...12 { c.fill(CGRect(x: 16 + x * 24, y: 88, width: 1, height: 97)) }
            for y in 0...4 { c.fill(CGRect(x: 16, y: 88 + y * 24, width: 289, height: 1)) }
            c.setLineWidth(2)
            for sign: CGFloat in [-1, 1] {
                c.setStrokeColor(rgb(sign < 0 ? 0xffc476 : 0x56e0d1))
                for x in 0...288 {
                    let theta = .pi * CGFloat(x) / 72 + 2 * phase * sign
                    let point = CGPoint(x: CGFloat(x + 16), y: 136 + 36 * sin(theta) * sign)
                    if x == 0 { c.move(to: point) } else { c.addLine(to: point) }
                }
                c.strokePath()
            }
            let bars = [0xf0f0f0, 0xf0f000, 0x00f0f0, 0x00f000, 0xf000f0, 0xf00000, 0x0000f0, 0]
            for (i, color) in bars.enumerated() {
                c.setFillColor(rgb(color))
                c.fill(CGRect(x: 16 + 36 * i, y: 34, width: 36, height: 28))
            }
            for i in 0..<16 {
                c.setFillColor(rgb(i * 0x111111))
                c.fill(CGRect(x: 16 + i * 18, y: 16, width: 18, height: 14))
            }
        }
        return (upper(1), upper(-1), lower)
    }

    private static let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private static let labelFont = CTFontCreateWithName("Menlo-Bold" as CFString, 12, nil)

    private static func pattern(width: Int, draw: (CGContext) -> Void) -> Data {
        var data = Data(count: width * rows * 4)
        data.withUnsafeMutableBytes { buffer in
            let info = CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.premultipliedFirst.rawValue
            let c = CGContext(data: buffer.baseAddress!, width: width, height: rows, bitsPerComponent: 8,
                              bytesPerRow: width * 4, space: colorSpace, bitmapInfo: info)!
            draw(c)
        }
        return data
    }

    private static func title(_ c: CGContext, _ text: String, _ x: CGFloat, _ y: CGFloat) {
        let line = NSAttributedString(string: text, attributes: [
            NSAttributedString.Key(kCTFontAttributeName as String): labelFont,
            NSAttributedString.Key(kCTForegroundColorAttributeName as String): rgb(0xdeedff)
        ])
        c.textPosition = CGPoint(x: x, y: y)
        CTLineDraw(CTLineCreateWithAttributedString(line), c)
    }

    private static func rgb(_ hex: Int, _ opacity: CGFloat = 1) -> CGColor {
        CGColor(red: CGFloat(hex >> 16) / 255, green: CGFloat((hex >> 8) & 255) / 255,
                blue: CGFloat(hex & 255) / 255, alpha: opacity)
    }

    private static func gradient(_ c: CGContext, _ colors: [Int], from a: CGPoint, to b: CGPoint) {
        let g = CGGradient(colorsSpace: colorSpace, colors: colors.map { rgb($0) } as CFArray, locations: nil)!
        c.drawLinearGradient(g, start: a, end: b, options: [])
    }

    private static func ball(_ c: CGContext, center: CGPoint, radius r: CGFloat, colors: [Int]) {
        c.saveGState()
        c.addEllipse(in: CGRect(x: center.x - r, y: center.y - r, width: r * 2, height: r * 2))
        c.clip()
        let g = CGGradient(colorsSpace: colorSpace, colors: colors.map { rgb($0) } as CFArray, locations: nil)!
        let light = CGPoint(x: center.x - r * 0.42, y: center.y + r * 0.58)
        c.drawRadialGradient(g, startCenter: light, startRadius: 0, endCenter: center, endRadius: r,
                             options: [.drawsAfterEndLocation])
        c.restoreGState()
    }
}
