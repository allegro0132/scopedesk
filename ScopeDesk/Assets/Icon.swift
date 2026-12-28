import CoreGraphics
import Foundation
import ImageIO

/// Rasterize the workbench mark at each native macOS icon size. No external
/// fonts, assets, or graphics session are required to build the application.
@main
enum ScopeIcon {
    static func main() throws {
        let dest = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        try FileManager.default.createDirectory(at: dest, withIntermediateDirectories: true)
        if CommandLine.arguments.dropFirst(2).first == "--ipad" {
            try render(1024, to: dest.appendingPathComponent("ScopeDesk.png"), fullBleed: true)
            return
        }
        for points in [16, 32, 128, 256, 512] {
            for scale in [1, 2] {
                let name = "icon_\(points)x\(points)" + (scale == 2 ? "@2x" : "") + ".png"
                try render(points * scale, to: dest.appendingPathComponent(name))
            }
        }
    }

    private static func render(_ size: Int, to url: URL, fullBleed: Bool = false) throws {
        let rgb = CGColorSpace(name: CGColorSpace.sRGB)!
        let alpha: CGImageAlphaInfo = fullBleed ? .noneSkipLast : .premultipliedLast
        let c = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
                          space: rgb, bitmapInfo: alpha.rawValue)!
        func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat, _ a: CGFloat = 1) -> CGColor {
            CGColor(colorSpace: rgb, components: [r, g, b, a])!
        }
        let scale = CGFloat(size) / 1024
        c.translateBy(x: 0, y: CGFloat(size))
        c.scaleBy(x: scale, y: -scale)
        let face = fullBleed ? CGPath(rect: CGRect(x: 0, y: 0, width: 1024, height: 1024), transform: nil) :
            CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824),
                   cornerWidth: 187, cornerHeight: 187, transform: nil)
        c.saveGState()
        c.setShadow(offset: CGSize(width: 0, height: -12 * scale), blur: 25 * scale, color: color(0, 0, 0, 0.38))
        c.addPath(face)
        c.fillPath()
        c.restoreGState()
        c.addPath(face)
        c.clip()
        func gradient(_ start: CGColor, _ end: CGColor, from: CGPoint, to: CGPoint) {
            let ramp = CGGradient(colorsSpace: rgb, colors: [start, end] as CFArray, locations: nil)!
            c.drawLinearGradient(ramp, start: from, end: to, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        }
        gradient(color(0.13, 0.32, 0.69), color(0.018, 0.035, 0.17), from: CGPoint(x: 330, y: 100),
                 to: CGPoint(x: 620, y: 924))
        if size >= 64 {
            let edge: CGFloat = fullBleed ? 0 : 100
            let steps = fullBleed ? 5 : 4
            for k in -steps...steps {
                let x = CGFloat(512 + 90 * k)
                c.setLineWidth(k == 0 ? 3 : 2)
                c.setStrokeColor(color(0.50, 0.81, 0.90, k == 0 ? 0.25 : 0.13))
                c.strokeLineSegments(between: [CGPoint(x: x, y: edge), CGPoint(x: x, y: 1024-edge),
                                                CGPoint(x: edge, y: x), CGPoint(x: 1024-edge, y: x)])
            }
        }
        c.addPath(face)
        c.setStrokeColor(color(1, 1, 1, 0.2))
        c.setLineWidth(9)
        c.strokePath()
        c.setLineCap(.round)
        c.setLineJoin(.round)
        c.setLineWidth(size < 64 ? 90 : 68)
        let pulse = ScopePulse.path(in: CGRect(x: 200, y: 217, width: 624, height: 590))
        c.saveGState()
        c.setShadow(offset: .zero, blur: 38 * scale, color: color(0.08, 0.95, 0.8, 0.58))
        c.setStrokeColor(color(0.25, 0.88, 0.8))
        c.addPath(pulse)
        c.strokePath()
        c.restoreGState()
        c.addPath(pulse)
        c.saveGState()
        c.replacePathWithStrokedPath()
        c.clip()
        gradient(color(0.94, 1, 1), color(0.10, 0.93, 0.95), from: CGPoint(x: 300, y: 290),
                 to: CGPoint(x: 670, y: 735))
        c.restoreGState()
        c.setFillColor(color(1, 0.69, 0.16))
        c.fillEllipse(in: CGRect(x: 764, y: 452, width: 120, height: 120))
        guard let png = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil),
              let image = c.makeImage() else { throw CocoaError(.fileWriteUnknown) }
        CGImageDestinationAddImage(png, image, nil)
        guard CGImageDestinationFinalize(png) else { throw CocoaError(.fileWriteUnknown) }
    }
}
