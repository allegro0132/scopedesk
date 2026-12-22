import AppKit
import SwiftUI

/// Offline display comparison. Input data is the numeric test envelope
/// emitted by stream_wait --levels-numeric. No host or extension connection.
@main @MainActor struct SD200ThresholdPlot {
    static func main() throws {
        guard CommandLine.arguments.count==2 else {throw SD200Plan.changed}
        let out=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let range=TomicFrontPreset(rangeMV:1000,bandMHz:20)!
        for card in ["A","B"] {
            let image=try Data(contentsOf:out.appendingPathComponent(card+".bin"))
            guard image.count==128+28672 else {throw SD200Plan.changed}
            var index=0
            func words(_ n:Int)->[UInt64] {
                guard n>=0,n<=(image.count-index)/8 else {return []}
                defer {index+=8*n}
                return FullAnalogAudit.words(image,index,n)
            }
            let table=try CalibrationReport(card:card,entry:456,meta:words(16)) {_,n in words(n/8)}
            let profile=TomicProfile(table,card:card,registryID:table.registryID)!.qualified(range)!
            let position=card=="A" ? TomicPosition(-2,1,acMask:1,loadMask:2)!:.zero
            let request=ThresholdRequest(arguments:card=="A" ? ["A","0","rising","101.125","h5"]:["B","1","falling","-86.250","auto"])!
            let match=ThresholdMatch.nearest(request,profile:profile,preset:range,position:position,acquisition:.records)!
            let adc=ThresholdADC.resolve(match,request:request,profile:profile,preset:range,
                                         position:position,acquisition:.records)!
            try JSONEncoder().encode(adc).write(to:out.appendingPathComponent(card+".json"),options:.withoutOverwriting)
            var images=[Data]()
            for lang:ScopeLanguage in [.simplifiedChinese,.english] {
                ScopeStrings.shared.language=lang
                let view=VStack(alignment:.leading,spacing:12) {
                    Text(card+String(request.input)+(request.rising ? " ↑":" ↓")+"  ·  1 Vpp  ·  20 MHz")
                        .font(mono(13)).foregroundStyle(DeskColor.ink)
                    SD200ThresholdADC(placement:adc,expanded:true)
                }.frame(width:272).padding(14).background(DeskColor.panel)
                    .environment(\.colorScheme,.dark)
                let renderer=ImageRenderer(content:view)
                renderer.scale=2
                guard let cg=renderer.cgImage,cg.width==600,cg.height>350,
                      let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]),
                      png.count>7000 else {throw ScopeError("Empty ADC preview")}
                try png.write(to:out.appendingPathComponent(card+"-"+lang.rawValue+".png"),options:.withoutOverwriting)
                print("ADC display",card,lang.rawValue,cg.width,cg.height,adc.edge.code,adc.rearm.code)
                images.append(png)
            }
            precondition(images[0] != images[1])
        }
    }
}
