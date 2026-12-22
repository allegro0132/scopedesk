import SwiftUI

/// A view of the verified service fields only. No clock arithmetic or
/// expiry calculation, and no dependence on a live temperature sensor.
struct SD200CalibrationCard: View {
    let record: CalibrationHistory

    private func section(_ title: String, _ item: CalibrationHistory.Record) -> some View {
        VStack(alignment:.leading,spacing:3) {
            HStack(alignment:.firstTextBaseline,spacing:6) {
                Text(title).font(.caption.weight(.semibold))
                Spacer(minLength:0)
                if let count=item.count {
                    Text(L("Count {0}",Int(count))).font(.caption.monospacedDigit())
                        .foregroundStyle(DeskColor.muted)
                }
            }
            if let time=item.storedTime {
                Text(time.stamp).font(mono(12,.medium))
            } else {
                Text(L("No valid date on file")).font(.caption).foregroundStyle(DeskColor.amber)
            }
            if let t=item.storedTemperatureC {
                Text(L("Board at calibration · {0} °C",t.formatted(.number.precision(.fractionLength(1...3)))))
                    .font(.caption.monospacedDigit()).foregroundStyle(DeskColor.muted)
            }
        }
    }

    var body: some View {
        VStack(alignment:.leading,spacing:9) {
            HStack(spacing:6) {
                Text(L("Calibration records · {0}",record.card)).font(.caption.bold())
                Spacer(minLength:0)
                Text(String(record.tableSHA256.prefix(8))).font(mono(10)).foregroundStyle(DeskColor.muted)
            }.foregroundStyle(DeskColor.accent)
            section(L("External calibration"),record.externalCalibration)
            Divider()
            section(L("Self-calibration"),record.selfCalibration)
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .foregroundStyle(DeskColor.ink).textSelection(.enabled)
        .padding(10).background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
        .fixedSize(horizontal:false,vertical:true)
    }
}
