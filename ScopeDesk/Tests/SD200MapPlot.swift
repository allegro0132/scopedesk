import AppKit
import SwiftUI

/// Render the same navigator used by the direct panel, without any device I/O.
@main @MainActor struct SD200MapPlot {
    static func main() throws {
        guard CommandLine.arguments.count>=3 else {throw SD200Recording.invalid}
        let output=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        for name in CommandLine.arguments.dropFirst(2) {
            let input=try SD200Recording.open(URL(fileURLWithPath:name))
            for section in input.sections {
                let item=try input.selecting(section)
                guard let file=item.streamFile else {throw SD200Recording.invalid}
                let map=file.overview
                let focus=map.boundaryPages.first ?? map.channels[0].widestPage
                let label=map.card+"-"+String(map.probeVersion)+"-"+String(map.divisor)
                var seen=[Data]()
                for lang:ScopeLanguage in [.simplifiedChinese,.english] {
                    ScopeStrings.shared.language=lang
                    let view=VStack(alignment:.leading,spacing:10) {
                        Text("PXIe-5160  ·  "+map.card+"  ·  ÷"+String(map.divisor))
                            .font(mono(13)).foregroundStyle(DeskColor.ink)
                        SD200StreamMap(map,page:focus,scales:item.streamLevels?.scales) {_ in}
                    }.frame(width:272).padding(14).background(DeskColor.panel)
                        .environment(\.colorScheme,.dark)
                    let renderer=ImageRenderer(content:view)
                    renderer.scale=2
                    guard let cg=renderer.cgImage,cg.width==600,cg.height>350,
                          let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]),
                          png.count>7000 else {throw ScopeError("Missing stream navigator")}
                    try png.write(to:output.appendingPathComponent(label+"-"+lang.rawValue+".png"),options:.withoutOverwriting)
                    seen.append(png)
                    print("Map",label,lang.rawValue,cg.width,cg.height,focus,map.pages.count)
                }
                precondition(seen[0] != seen[1])
            }
        }
    }
}
