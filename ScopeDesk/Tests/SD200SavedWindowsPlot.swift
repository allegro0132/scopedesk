import AppKit
import SwiftUI

/// Render a local archive with the same record selection as the device pane.
@main @MainActor struct SD200SavedWindowsPlot {
    static func main() throws {
        guard CommandLine.arguments.count>=3 else {throw SD200Recording.invalid}
        let dir=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        for path in CommandLine.arguments.dropFirst(2) {
            try autoreleasepool {
                let url=URL(fileURLWithPath:path)
                let item=try SD200Recording.open(url)
                guard let report=SD200SavedWindows(item) else {throw SD200Recording.invalid}
                let selected=item.sections[item.sections.count/2]
                for row in report.cards {
                    guard row.records.map(\.section)==item.sections,
                          row.nearest(0)==item.sections.first, row.nearest(1)==item.sections.last,
                          row.nearest(.nan)==nil, row.nearest(-1)==nil, row.nearest(1.1)==nil,
                          row.records.first?.firstGroup==0, row.records.first?.gapBeforeGroups==nil,
                          row.records.last?.endGroupExclusive==row.spanGroups,
                          row.savedGroups+row.unsavedGroups==row.spanGroups,
                          row.records.compactMap(\.gapBeforeGroups).reduce(0,+)==row.unsavedGroups
                    else {throw SD200Recording.invalid}
                    for w in row.records {
                        let pos=Double(w.referenceGroup)/Double(row.spanGroups)
                        guard w.endGroupExclusive-w.firstGroup==FullAnalogRecord.groups,
                              w.referenceGroup-w.firstGroup==item.pretriggerGroups,
                              row.nearest(pos)==w.section,
                              try SD200SavedWindows(item.selecting(w.section))==report
                        else {throw SD200Recording.invalid}
                    }
                    print(url.lastPathComponent,row.card,"span",row.spanGroups,"unsaved",row.unsavedGroups,"sections",row.records.count)
                }
                let json=JSONEncoder()
                json.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
                let name=url.deletingPathExtension().lastPathComponent
                try json.encode(report).write(to:dir.appendingPathComponent(name+".json"),options:.withoutOverwriting)
                var images=[Data]()
                for lang:ScopeLanguage in [.simplifiedChinese,.english] {
                    ScopeStrings.shared.language=lang
                    let view=VStack(alignment:.leading,spacing:12) {
                        Text(verbatim:"SD200   /   "+url.lastPathComponent)
                            .font(mono(12)).foregroundStyle(DeskColor.ink)
                        SD200SavedWindowsView(report,selected:selected,expanded:true) {_ in}
                    }.frame(width:272).padding(14).background(DeskColor.panel).environment(\.colorScheme,.dark)
                    let renderer=ImageRenderer(content:view)
                    renderer.scale=2
                    guard let cg=renderer.cgImage,cg.width==600,cg.height>300,
                          let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]),
                          png.count>6000 else {throw ScopeError("Missing window timeline")}
                    try png.write(to:dir.appendingPathComponent(name+"-"+lang.rawValue+".png"),options:.withoutOverwriting)
                    images.append(png)
                }
                precondition(images[0] != images[1])
            }
        }
    }
}
