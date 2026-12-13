import CoreGraphics

enum ScopePulse {
    /// Draw in screen coordinates (positive y downward).
    static func path(in rect: CGRect) -> CGPath {
        let line = CGMutablePath()
        for (i, p) in [CGPoint(x: 0, y: 0.54), CGPoint(x: 0.17, y: 0.54),
                       CGPoint(x: 0.33, y: 0.09), CGPoint(x: 0.52, y: 0.91),
                       CGPoint(x: 0.72, y: 0.28), CGPoint(x: 0.83, y: 0.54),
                       CGPoint(x: 1, y: 0.54)].enumerated() {
            let point = CGPoint(x: rect.minX + p.x * rect.width, y: rect.minY + p.y * rect.height)
            if i == 0 { line.move(to: point) } else { line.addLine(to: point) }
        }
        return line
    }
}
