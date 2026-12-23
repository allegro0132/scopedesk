import CoreGraphics

enum ScopePulse {
    /// A single oscilloscope sweep in screen coordinates.
    static func path(in rect: CGRect) -> CGPath {
        func p(_ x:CGFloat,_ y:CGFloat)->CGPoint {
            CGPoint(x:rect.minX+x*rect.width,y:rect.minY+y*rect.height)
        }
        let line = CGMutablePath()
        line.move(to:p(0,0.5))
        line.addLine(to:p(0.10,0.5))
        line.addCurve(to:p(0.31,0.08),control1:p(0.21,0.5),control2:p(0.20,0.08))
        line.addCurve(to:p(0.67,0.92),control1:p(0.46,0.08),control2:p(0.52,0.92))
        line.addCurve(to:p(0.90,0.5),control1:p(0.80,0.92),control2:p(0.77,0.5))
        line.addLine(to:p(1,0.5))
        return line
    }
}
