import SwiftUI

/// The mini starts with files and explicit examples. Listing a recording only
/// reads file metadata. Full decoding belongs to the selected document.
struct PadLibrary: View {
    @ObservedObject var language: DeskLanguage
    let choose: () -> Void
    let open: (URL) -> Void
    let example: (PadExample) -> Void
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var recordings: [Item]=[]
    @State private var loading=true

    private struct Item: Identifiable, Sendable {
        let id: URL
        let modified: Date
        let bytes: Int64
    }

    nonisolated private static func files() -> [Item] {
        let keys:Set<URLResourceKey>=[.contentModificationDateKey,.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey]
        let urls=(try? FileManager.default.contentsOfDirectory(at:.documentsDirectory,
                includingPropertiesForKeys:Array(keys),options:.skipsHiddenFiles)) ?? []
        return urls.compactMap {url -> Item? in
            guard ["scope","pxcap","csv","wav","sigmf-meta"].contains(url.pathExtension.lowercased()),
                  let info=try? url.resourceValues(forKeys:keys),
                  info.isRegularFile==true,info.isSymbolicLink==false,
                  let modified=info.contentModificationDate,let bytes=info.fileSize else {return nil}
            return Item(id:url,modified:modified,bytes:Int64(bytes))
        }.sorted {
            if $0.modified != $1.modified {return $0.modified > $1.modified}
            return $0.id.lastPathComponent < $1.id.lastPathComponent
        }
    }

    private func refresh() async {
        let items=await Task.detached(priority:.utility) {Self.files()}.value
        guard !Task.isCancelled else {return}
        recordings=items
        loading=false
    }

    var body: some View {
        GeometryReader {proxy in
            let narrow=proxy.size.width<560
            let columns=typeSize.isAccessibilitySize || proxy.size.width<370 ? 1:proxy.size.width<932 ? 2:4
            let inset:CGFloat=narrow ? 16:32
            let compact=proxy.size.height<520
            VStack(spacing:0) {
                HStack(spacing:narrow ? 8:16) {
                    PulseMark().frame(width:34,height:28)
                    Text(verbatim:"ScopeDesk").font(.system(size:narrow ? 19:23,weight:.semibold,design:.rounded))
                    Spacer(minLength:0)
                    Button(action:choose) {
                        Label(L("Open file"),systemImage:"folder").font(.body.weight(.semibold))
                            .labelStyle(PadLabelStyle(iconOnly:narrow)).frame(minWidth:32,minHeight:30)
                    }.buttonStyle(.borderedProminent).foregroundStyle(DeskColor.well)
                        .keyboardShortcut("o").accessibilityIdentifier("pad.open")
                    Menu {
                        LanguagePicker(language:language)
                        WaveformUnitPicker()
                        if let url=URL(string:UIApplication.openSettingsURLString) {
                            Divider()
                            Link(destination:url) {
                                Label(L("Open iPad Settings"),systemImage:"arrow.up.forward.app")
                            }.accessibilityIdentifier("pad.systemSettings")
                        }
                    } label:{
                        Image(systemName:"gearshape").imageScale(.large).frame(width:44,height:44)
                    }.accessibilityLabel(L("Settings")).accessibilityIdentifier("pad.settings")
                }
                .padding(.horizontal,inset).frame(minHeight:compact ? 56:70).background(DeskColor.panel)
                DeskDivider()
                ScrollView {
                    VStack(alignment:.leading,spacing:compact ? 22:34) {
                        VStack(alignment:.leading,spacing:14) {
                            Text(L("Example signals")).font(.title2.weight(.semibold))
                            LazyVGrid(columns:Array(repeating:GridItem(.flexible(),spacing:14),count:columns),spacing:14) {
                                ForEach(PadExample.allCases,id:\.self) {kind in
                                    Button {example(kind)} label:{
                                        VStack(alignment:.leading,spacing:0) {
                                            PadSampleTrace(kind:kind)
                                                .frame(height:compact ? 76:columns==1 ? 92:128)
                                                .background(DeskColor.well)
                                            DeskDivider()
                                            HStack(spacing:6) {
                                                Text(kind.title).font(.headline).lineLimit(2).minimumScaleFactor(0.78)
                                                Spacer(minLength:0)
                                                Image(systemName:"chevron.right").font(.caption.bold()).foregroundStyle(DeskColor.muted)
                                            }.padding(.horizontal,14).frame(minHeight:54)
                                        }.background(DeskColor.panel).clipShape(.rect(cornerRadius:15))
                                            .overlay(RoundedRectangle(cornerRadius:15).strokeBorder(DeskColor.line))
                                    }.buttonStyle(.plain).accessibilityLabel(kind.title)
                                        .accessibilityIdentifier("pad.example."+kind.rawValue)
                                }
                            }
                        }
                        VStack(alignment:.leading,spacing:14) {
                            HStack(alignment:.firstTextBaseline) {
                                Text(L("On this iPad")).font(.title2.weight(.semibold))
                                if !recordings.isEmpty {
                                    Text(recordings.count,format:.number).font(.headline.monospacedDigit())
                                        .foregroundStyle(DeskColor.muted)
                                }
                            }
                            if loading {ProgressView().frame(maxWidth:.infinity,minHeight:90)}
                            else if recordings.isEmpty {
                                Button(action:choose) {
                                    VStack(spacing:10) {
                                        Image(systemName:"folder.badge.plus").font(.largeTitle).foregroundStyle(DeskColor.accent)
                                        Text(L("Browse recordings")).font(.headline)
                                        Text(L("Open a recording in Files or export a waveform from an example to save it here."))
                                            .font(.subheadline).foregroundStyle(DeskColor.muted).multilineTextAlignment(.center)
                                            .fixedSize(horizontal:false,vertical:true)
                                    }.padding(20).frame(maxWidth:.infinity,minHeight:compact ? 134:174)
                                        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:16))
                                        .overlay(RoundedRectangle(cornerRadius:16).strokeBorder(DeskColor.line,style:StrokeStyle(lineWidth:1,dash:[6,5])))
                                }.buttonStyle(.plain).accessibilityIdentifier("pad.browse")
                            } else {
                                LazyVStack(spacing:0) {
                                    ForEach(Array(recordings.enumerated()),id:\.element.id) {index,item in
                                        if index>0 {DeskDivider()}
                                        Button {open(item.id)} label:{row(item,narrow:narrow)}
                                            .buttonStyle(.plain).accessibilityIdentifier("pad.recent.\(index)")
                                    }
                                }.background(DeskColor.panel,in:RoundedRectangle(cornerRadius:16))
                            }
                        }
                    }.frame(maxWidth:1080,alignment:.leading)
                        .padding(.horizontal,inset).padding(.vertical,compact ? 18:30)
                        .frame(maxWidth:.infinity)
                }.refreshable {await refresh()}
            }
        }.task(id:phase) {if phase == .active {await refresh()}}
    }

    private func row(_ item:Item,narrow:Bool) -> some View {
        HStack(spacing:14) {
            Image(systemName:"waveform").font(.title3).foregroundStyle(DeskColor.accent)
                .frame(width:42,height:42).background(DeskColor.accent.opacity(0.10),in:RoundedRectangle(cornerRadius:11))
            VStack(alignment:.leading,spacing:5) {
                Text(verbatim:item.id.lastPathComponent).font(.headline).lineLimit(1).truncationMode(.middle)
                Text(item.modified,format:.dateTime.month().day().hour().minute())
                    .font(.subheadline).foregroundStyle(DeskColor.muted)
            }
            Spacer(minLength:0)
            if !narrow {
                Text(verbatim:ByteCountFormatter.string(fromByteCount:item.bytes,countStyle:.file))
                    .font(.subheadline.monospacedDigit()).foregroundStyle(DeskColor.muted)
            }
            Image(systemName:"chevron.right").foregroundStyle(DeskColor.muted)
        }.padding(.horizontal,18).frame(minHeight:76).contentShape(Rectangle())
    }
}

private struct PadSampleTrace: View {
    let kind: PadExample
    var body: some View {
        Canvas {context,size in
            let width=size.width, height=size.height
            var grid=Path()
            for i in 1..<10 {
                let x=width*CGFloat(i)/10
                grid.move(to:.init(x:x,y:0));grid.addLine(to:.init(x:x,y:height))
            }
            for i in 1..<6 {
                let y=height*CGFloat(i)/6
                grid.move(to:.init(x:0,y:y));grid.addLine(to:.init(x:width,y:y))
            }
            context.stroke(grid,with:.color(DeskColor.line),lineWidth:0.6)
            func trace(_ color:Color,_ y:(Double)->Double) {
                var path=Path()
                for i in 0...360 {
                    let t=Double(i)/360
                    let point=CGPoint(x:t*width,y:y(t)*height)
                    if i==0 {path.move(to:point)} else {path.addLine(to:point)}
                }
                context.stroke(path,with:.color(color),style:.init(lineWidth:1.6,lineJoin:.round))
            }
            switch kind {
            case .analog:
                trace(DeskColor.trace("A0")) {0.20+0.085*sin(4.8*Double.pi*$0)}
                trace(DeskColor.trace("A1")) {0.405+0.085*cos(4.8*Double.pi*$0)}
                trace(DeskColor.trace("B0")) {sin(4.8*Double.pi*$0)>=0 ? 0.55:0.68}
                trace(DeskColor.trace("B1")) {0.74+0.17*abs(2*($0*2.4).truncatingRemainder(dividingBy:1)-1)}
            case .logic:
                let bits=[1,1,0,1,0,0,1,1,0,1,0,1,1,1,0,0,1,0,0,1,1]
                for (lane,color) in [DeskColor.accent,DeskColor.blue].enumerated() {
                    var path=Path()
                    for (i,bit) in bits.enumerated() {
                        let y=height*(0.16+0.395*Double(lane)+0.27*Double(bit ^ lane))
                        let x=width*CGFloat(i)/CGFloat(bits.count)
                        if i==0 {path.move(to:.init(x:x,y:y))} else {path.addLine(to:.init(x:x,y:y))}
                        path.addLine(to:.init(x:width*CGFloat(i+1)/CGFloat(bits.count),y:y))
                    }
                    context.stroke(path,with:.color(color),lineWidth:1.65)
                }
            case .audio:
                trace(DeskColor.amber) {t in
                    0.5+0.29*sin(12*Double.pi*t)+0.09*sin(24*Double.pi*t)+0.04*cos(48*Double.pi*t)
                }
            case .radio:
                let step=min(width,height)/4.8
                for i in 0..<16 {
                    for j in 0..<18 {
                        let x=width/2+(Double(i%4)-1.5)*step+3.6*sin(Double(j*31+i))
                        let y=height/2+(Double(i/4)-1.5)*step+3.6*cos(Double(j*13+i))
                        context.fill(Path(ellipseIn:CGRect(x:x-1,y:y-1,width:2,height:2)),
                                     with:.color(DeskColor.holdMean.opacity(0.73)))
                    }
                }
            }
        }.accessibilityHidden(true)
    }
}
