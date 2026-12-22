import AppKit
import SwiftUI

/// Render the real panel readout from a pair of already saved table files.
@main @MainActor struct SD200BNCPlot {
    static func main() throws {
        let paths=CommandLine.arguments
        guard paths.count==4 else {throw CalibrationHistory.invalid}
        let output=URL(fileURLWithPath:paths[3],isDirectory:true)
        let files=try paths[1...2].map { try Data(contentsOf:URL(fileURLWithPath:$0)) }
        var renders=[Data]()
        for language:ScopeLanguage in [.simplifiedChinese,.english] {
            ScopeStrings.shared.language=language
            for ohm in [1_000_000,50] {
                let ac=ohm==50
                let pair=try files.enumerated().map { i,file in
                    let request=TomicBNCRequest(card:i==0 ? "A":"B",ohm:ohm,ac:ac,rising:!ac,levelMV:40)!
                    return try TomicBNCPreview.archived(file,request:request)
                }
                let kind=ac ? "50 Ω  ·  AC":"1 MΩ  ·  DC"
                let label=ac ? L("Falling"):L("Rising")
                let view=VStack(alignment:.leading,spacing:13) {
                    HStack(alignment:.firstTextBaseline) {
                        Text(L("TRIG connector · preview")).font(.headline)
                        Spacer()
                        Text(verbatim:"PXIe-5160").font(mono(12,.medium)).foregroundStyle(DeskColor.muted)
                    }
                    Text(kind+"  ·  "+label+"  ·  +40 mV  ·  "+L("Default hysteresis"))
                        .font(mono(12,.medium)).foregroundStyle(DeskColor.accent)
                    HStack(alignment:.top,spacing:14) {
                        ForEach(pair,id:\.card) { item in
                            VStack(alignment:.leading,spacing:6) {
                                HStack {
                                    Text(verbatim:"TRIG  ·  "+item.card).font(mono(13,.semibold))
                                    Spacer()
                                    Text(verbatim:"v"+String(item.tableVersion)+"   "+String(item.tableSHA256.prefix(8))).font(mono(10)).foregroundStyle(DeskColor.muted)
                                }
                                SD200BNCResult(preview:item)
                            }.frame(width:224)
                        }
                    }
                    DeskHint(L("TRIG supplies a trigger only. External triggering is unverified."))
                }.frame(width:462).padding(18).background(DeskColor.panel)
                    .foregroundStyle(DeskColor.ink)
                    .environment(\.colorScheme,.dark)
                let renderer=ImageRenderer(content:view)
                renderer.scale=2
                guard let cg=renderer.cgImage,cg.width==996,cg.height>440,
                      let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]),
                      png.count>12500 else {throw CalibrationHistory.invalid}
                let name="trig-"+String(ohm)+"-"+language.rawValue+".png"
                try png.write(to:output.appendingPathComponent(name),options:.withoutOverwriting)
                renders.append(png)
                print(name,cg.width,cg.height)
            }
        }
        precondition(Set(renders).count==4)
    }
}
