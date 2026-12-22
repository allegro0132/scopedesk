import AppKit
import SwiftUI

/// Render the direct panel using only the synthetic calibration.cpp fixture.
@main @MainActor struct SD200CalibrationPlot {
    static func main() throws {
        guard CommandLine.arguments.count==3 else {throw CalibrationHistory.invalid}
        let output=URL(fileURLWithPath:CommandLine.arguments[2],isDirectory:true)
        let data=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        let n=PXIeCalibrationScalars+PXIeCalibrationHistoryScalars+CalibrationReport.bytes/8
        guard data.count==8*n else {throw CalibrationHistory.invalid}
        var words=[UInt64](repeating:0,count:n)
        _=words.withUnsafeMutableBytes{data.copyBytes(to:$0)}
        let table=try CalibrationReport(card:"A",entry:456,meta:Array(words.prefix(PXIeCalibrationScalars))) { page,bytes in
            let first=PXIeCalibrationScalars+(page-PXIeCalibrationFirst)*bytes/8
            return Array(words[first..<(first+bytes/8)])
        }
        let original=Array(words.suffix(PXIeCalibrationHistoryScalars))
        for missing in [false,true] {
            var wire=original
            if missing {wire[12]=0;wire[13]=0;wire[15]=0}
            let record=try CalibrationHistory(table,words:wire)
            let key=missing ? "partial":"complete"
            var plots=[Data]()
            for lang:ScopeLanguage in [.simplifiedChinese,.english] {
                ScopeStrings.shared.language=lang
                let title = "PXIe-5160   ·   "+L("Simulated input").uppercased()
                let view=VStack(alignment:.leading,spacing:10) {
                    Text(title).font(mono(12)).foregroundStyle(DeskColor.amber)
                    SD200CalibrationCard(record:record)
                    DeskHint(L("Times are shown as stored. The time zone is unknown. Missing fields are omitted."))
                }.frame(width:242).padding(14).background(DeskColor.panel)
                    .environment(\.colorScheme,.dark)
                let renderer=ImageRenderer(content:view)
                renderer.scale=2
                guard let cg=renderer.cgImage,cg.width==540,cg.height>330,
                      let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]),
                      png.count>5500 else {throw CalibrationHistory.invalid}
                try png.write(to:output.appendingPathComponent(key+"-"+lang.rawValue+".png"),options:.withoutOverwriting)
                plots.append(png)
                print(key,lang.rawValue,cg.width,cg.height)
            }
            precondition(plots[0] != plots[1])
        }
    }
}
