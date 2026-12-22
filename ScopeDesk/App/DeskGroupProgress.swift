import SwiftUI

/// Four manual captures, not a continuous sweep. The accent marks the
/// next pass, with checks only for archives acknowledged by both drivers.
struct DeskGroupProgress:View {
    let current:Int

    var body:some View {
        VStack(alignment:.leading,spacing:6) {
            Text(L("Group {0} of {1}",current,JointSeriesPass.limit))
                .font(.system(size:12,weight:.semibold))
            HStack(spacing:5) {
                ForEach(1...JointSeriesPass.limit,id:\.self) { i in
                    let passed=i<current,active=i==current
                    HStack(spacing:5) {
                        Text(verbatim:String(i)).font(mono(12,.medium))
                        if passed {Image(systemName:"checkmark").font(.caption2)}
                        else if active {Image(systemName:"arrow.right").font(.caption2)}
                    }
                    .foregroundStyle(active ? DeskColor.background:passed ? DeskColor.accent:DeskColor.muted)
                    .frame(maxWidth:.infinity,minHeight:24)
                    .background(active ? DeskColor.accent:DeskColor.raised,in:RoundedRectangle(cornerRadius:5))
                }
            }.accessibilityHidden(true)
        }.accessibilityIdentifier("desk.series.progress")
    }
}
