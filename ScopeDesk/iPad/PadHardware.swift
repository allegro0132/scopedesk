import SwiftUI

struct PadPanel<Content: View>: View {
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment:.leading,spacing:18) {content}
            .frame(maxWidth:.infinity,alignment:.leading).padding(22)
            .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:20))
            .overlay(RoundedRectangle(cornerRadius:20).strokeBorder(DeskColor.line))
    }
}

/// The lamps show only enumerated modules. The drawing remains a wiring
/// guide when disconnected, and never simulates an acquisition.
private struct PadChassis: View {
    let devices: DeskDevices
    let group: DeskLiveGroup
    private func detected(_ port: Int) -> Bool {
        devices.list.contains {$0.port == port && $0.channels == (port == 4 ? 0:2)}
    }

    var body: some View {
        Canvas { context, size in
            let sx = size.width/456, sy = size.height/220
            let scale = min(sx,sy)
            context.translateBy(x:(size.width-456*scale)/2,y:(size.height-220*scale)/2)
            context.scaleBy(x:scale,y:scale)
            let metal=Color(red:0.18,green:0.22,blue:0.27)
            let dim=DeskColor.muted.opacity(0.5)
            let rim=Color.white.opacity(0.21)
            func box(_ x:CGFloat,_ y:CGFloat,_ w:CGFloat,_ h:CGFloat,_ radius:CGFloat,_ color:Color,_ border:Color?=nil) {
                let path=Path(roundedRect:CGRect(x:x,y:y,width:w,height:h),cornerRadius:radius)
                context.fill(path,with:.color(color))
                if let border {context.stroke(path,with:.color(border),lineWidth:1)}
            }
            func dot(_ x:CGFloat,_ y:CGFloat,_ r:CGFloat,_ color:Color) {
                let path=Path(ellipseIn:CGRect(x:x-r,y:y-r,width:2*r,height:2*r))
                context.fill(path,with:.color(color))
            }
            func label(_ text:String,_ x:CGFloat,_ y:CGFloat,_ color:Color,_ size:CGFloat=11) {
                context.draw(Text(verbatim:text).font(mono(size,.semibold)).foregroundColor(color),at:CGPoint(x:x,y:y))
            }
            func connector(_ x:CGFloat,_ y:CGFloat,_ color:Color) {
                dot(x,y,16,DeskColor.well)
                dot(x,y,14.6,DeskColor.muted)
                dot(x,y,12.6,metal)
                dot(x,y,10,color)
                dot(x,y,8.2,DeskColor.well)
                dot(x,y,4,Color(red:0.56,green:0.48,blue:0.31))
                dot(x,y,2,DeskColor.well)
            }
            // iPad, Thunderbolt cable, then controller and two instrument slots.
            let cable = detected(4) ? DeskColor.accent:dim
            box(6,51,87,118,10,metal,rim)
            box(11,56,77,108,6,DeskColor.well)
            box(35,158,29,1.5,1,dim)
            context.stroke(Path(ScopePulse.path(in:CGRect(x:22,y:90,width:55,height:38))),
                           with:.color(DeskColor.accent),style:.init(lineWidth:3,lineCap:.round,lineJoin:.round))
            label("iPad Pro",50,187,DeskColor.muted)
            box(93,108,92,4,1,cable)
            box(93,104,14,12,2,metal,rim)
            var bolt=context.resolve(Image(systemName:"bolt.fill"))
            bolt.shading = .color(cable)
            context.draw(bolt,in:CGRect(x:127,y:78,width:13,height:20))
            box(115,101,37,18,4,metal,rim)
            label("3→2",133,110,DeskColor.ink,10)
            label("TB2",133,130,DeskColor.muted)
            box(174,10,275,200,10,DeskColor.well,rim)
            for row in [18.0,202.0] {
                for col in stride(from:191.0,to:434,by:9) {box(col,row-2,5,3,1.5,metal)}
            }
            for (index,port) in [4,2,3].enumerated() {
                let x=CGFloat(index)*86+186
                let active=detected(port)
                let light=active ? DeskColor.accent:dim
                let selected=group.ports.contains(port)
                let role=port == 2 ? "A":"B"
                box(x,26,80,168,4,metal,selected ? DeskColor.accent.opacity(0.58):rim)
                box(x+1,27,78,22,3,Color.black.opacity(0.24))
                label(port == 4 ? "PXIe-8379":"PXIe-5160",x+40,38,DeskColor.ink,11)
                dot(x+14,62,4,light)
                label(port == 4 ? "MXI":role,x+41,62,DeskColor.ink,13)
                if port == 4 {
                    box(x+8,95,64,30,4,DeskColor.well,rim)
                    box(x+14,101,45,18,5,metal,rim)
                    box(158,103,66,14,3,cable)
                    box(158,103,13,14,3,metal)
                    for i in 0..<3 {box(x+12,142+CGFloat(i)*6,54,2,1,dim)}
                } else {
                    for i in 0..<2 {
                        let name=role+String(i), y=CGFloat(i)*46+97
                        let color=DeskColor.trace(name)
                        connector(x+27,y,color)
                        label(name,x+59,y,color,13)
                    }
                }
                box(x+1,170,78,23,3,Color.black.opacity(0.2))
                label("P"+String(port),x+40,182,DeskColor.muted)
                for pin in [x+9,x+71] {dot(pin,182,3,dim);box(pin-2,181.5,4,1,0,metal)}
            }
        }
        .frame(maxWidth:.infinity).aspectRatio(456/220,contentMode:.fit)
        .accessibilityHidden(true)
    }
}

struct PadHardware: View {
    @ObservedObject var owner: DeskModel
    @ObservedObject var language: DeskLanguage
    @Binding var share: PadShare?
    let example: (PadExample) -> Void
    let history,clip: () -> Void
    let open: (URL) -> Void
    @State private var exporting=false
    @State private var guide=false
    @State private var diagnostics=false
    @State private var recordings=[URL]()
    @Environment(\.scenePhase) private var phase

    private var disabled: Bool {owner.locked || exporting || owner.continuous != nil}
    private var state: DeskDeviceState {owner.devices.state}
    private var canBind: Bool {PadBinding.canExport(owner.devices.observation.status)}
    private var subtitle: String {
        #if targetEnvironment(simulator)
        return L("Simulator · offline")
        #else
        if canBind {return L("Pair identified")}
        return state.title
        #endif
    }
    private var detail: String {
        #if targetEnvironment(simulator)
        return L("Connect the chassis to an iPad Pro to check the PCIe link. Open a recording or an example here.")
        #else
        if canBind {return L("Export this iPad’s port map for the chassis-bound acquisition build.")}
        if owner.devices.observation.binding?.otherTunnelFunctions ?? 0 > 0 {
            return L("Unexpected devices on the PXIe backplane. Check the chassis layout.")
        }
        if owner.pointCaptureReady {return L("The pair passed the driver check. Verify the signal connections before starting.")}
        return state.explanation
        #endif
    }
    private var tint: Color {
        if canBind {return DeskColor.accent}
        return state.tint
    }

    var body: some View {
        GeometryReader { geometry in
            let narrow=geometry.size.width<660
            let horizontal=geometry.size.width>=965 && geometry.size.width>geometry.size.height
            VStack(spacing:0) {
                topBar(narrow:narrow)
                DeskDivider()
                ScrollView {
                    let layout = horizontal ? AnyLayout(HStackLayout(alignment:.top,spacing:20)):
                                              AnyLayout(VStackLayout(spacing:18))
                    layout {
                        VStack(spacing:16) {
                            connection(sideBySide:!horizontal && !narrow)
                            if owner.liveRecording != nil || owner.lastContinuous != nil || owner.streamClip != nil {recent}
                        }
                        PadAcquisition(owner:owner,exporting:exporting,exportBinding:exportBinding)
                            .frame(width:horizontal ? min(432,geometry.size.width*0.405):nil)
                    }
                    .frame(maxWidth:horizontal ? 1112:min(800,max(710,geometry.size.width-120)))
                    .padding(.horizontal,narrow ? 12:28).padding(.vertical,narrow ? 16:28)
                    .frame(maxWidth:.infinity,minHeight:max(0,geometry.size.height-78),alignment:.center)
                }
                .scrollBounceBehavior(.basedOnSize)
            }
        }
        .sheet(isPresented:$guide) {PadGuide()}
        .sheet(isPresented:$diagnostics) {PadConnectionSheet(owner:owner)}
        .task(id:phase) {
            guard phase == .active else {return}
            let files=await Task.detached(priority:.utility) {Self.localFiles()}.value
            if !Task.isCancelled {recordings=files}
        }
    }

    /// Read only metadata in our own Documents folder. A multi-gigabyte
    /// recording is opened and verified only after the operator selects it.
    nonisolated private static func localFiles() -> [URL] {
        let keys:Set<URLResourceKey>=[.contentModificationDateKey,.isRegularFileKey,.isSymbolicLinkKey]
        let urls=(try? FileManager.default.contentsOfDirectory(at:.documentsDirectory,
            includingPropertiesForKeys:Array(keys),options:.skipsHiddenFiles)) ?? []
        return urls.compactMap {url -> (URL,Date)? in
            guard url.pathExtension.lowercased()=="scope",let info=try? url.resourceValues(forKeys:keys),
                  info.isRegularFile==true,info.isSymbolicLink==false,let date=info.contentModificationDate
            else {return nil}
            return (url,date)
        }.sorted {$0.1>$1.1}.prefix(6).map(\.0)
    }

    @ViewBuilder private var openFile:some View {
        if recordings.isEmpty {
            Button {owner.choose()} label:{Label(L("Open file"),systemImage:"folder").frame(minWidth:44,minHeight:44)}
                .keyboardShortcut("o",modifiers:.command)
        } else {
            Menu {
                Button {owner.choose()} label:{Label(L("Browse Files"),systemImage:"folder")}
                    .keyboardShortcut("o",modifiers:.command)
                Section(L("Recent recordings")) {
                    ForEach(Array(recordings.enumerated()),id:\.element) {index,url in
                        Button {open(url)} label:{
                            Label(url.lastPathComponent,systemImage:"waveform")
                        }.accessibilityIdentifier("pad.recent.\(index)")
                    }
                }
            } label:{
                Label(L("Open file"),systemImage:"folder").frame(minWidth:44,minHeight:44)
            }
        }
    }

    private func topBar(narrow:Bool) -> some View {
        HStack(spacing:narrow ? 4:15) {
            PulseMark().frame(width:34,height:30)
            Text(verbatim:"ScopeDesk").font(.system(size:narrow ? 17:22,weight:.semibold,design:.rounded))
            Spacer(minLength:0)
            Group {
                openFile.accessibilityIdentifier("pad.open")
                Menu {
                    ForEach(PadExample.allCases,id:\.self) {kind in
                        Button {example(kind)} label:{Label(kind.title,systemImage:kind.symbol)}
                            .accessibilityIdentifier("pad.example."+kind.rawValue)
                    }
                } label:{Label(L("Examples"),systemImage:"waveform.path.ecg.rectangle").frame(minWidth:44,minHeight:44)}
                    .accessibilityIdentifier("pad.examples")
            }.disabled(disabled)
            Menu {
                LanguagePicker(language:language)
                WaveformUnitPicker()
                Divider()
                Button {guide=true} label:{Label(L("Connection guide"),systemImage:"questionmark.circle")}
                Button {diagnostics=true} label:{
                    Label(L("Check connection"),systemImage:"doc.text.magnifyingglass")
                }.disabled(disabled)
            } label:{
                Image(systemName:"gearshape").imageScale(.large).frame(width:44,height:44)
            }.accessibilityLabel(L("Settings")).accessibilityIdentifier("pad.settings")
        }
        .labelStyle(PadLabelStyle(iconOnly:narrow))
        .font(.subheadline.weight(.medium)).padding(.horizontal,narrow ? 12:26)
        .frame(minHeight:66).background(DeskColor.panel)
    }

    private func connection(sideBySide:Bool) -> some View {
        PadPanel {
            HStack {
                Label("Thunderbolt",systemImage:"bolt.fill").font(.title2.weight(.semibold))
                Spacer(minLength:4)
                #if !targetEnvironment(simulator)
                Button {owner.rescanDevices()} label:{
                    if owner.devices.scanning || owner.devices.rechecking {ProgressView()}
                    else {Label(L("Scan again"),systemImage:"arrow.clockwise").font(.subheadline)}
                }.frame(minWidth:44,minHeight:44)
                .disabled(disabled || owner.devices.scanning || owner.devices.rechecking)
                .accessibilityIdentifier("pad.scan")
                #endif
            }
            VStack(alignment:.leading,spacing:8) {
                HStack(spacing:8) {
                    Circle().fill(tint).frame(width:8,height:8)
                    Text(subtitle).font(.headline).foregroundStyle(tint)
                }
                Text(detail).font(.subheadline).foregroundStyle(DeskColor.muted)
                    .fixedSize(horizontal:false,vertical:true)
            }
            let layout = sideBySide ? AnyLayout(HStackLayout(spacing:20)):AnyLayout(VStackLayout(spacing:18))
            layout {
                PadChassis(devices:owner.devices,group:owner.liveGroup)
                    .padding(.horizontal,10).padding(.vertical,8)
                    .background(DeskColor.well,in:RoundedRectangle(cornerRadius:12))
                    .frame(maxWidth:sideBySide ? 332:nil)
                VStack(spacing:12) {
                    ForEach([4,2,3],id:\.self) {port in node(port)}
                }
            }
            DeskDivider()
            HStack {
                Button {guide=true} label:{Label(L("Connection guide"),systemImage:"questionmark.circle")}
                    .frame(minHeight:44).accessibilityIdentifier("pad.guide")
                Spacer()
                Button {diagnostics=true} label:{
                    Label(L("Check connection"),systemImage:"checklist").frame(minHeight:44)
                }.disabled(disabled).accessibilityIdentifier("pad.diagnostics")
            }.font(.subheadline)
        }
    }

    private func node(_ port: Int) -> some View {
        let item=owner.devices.list.first {$0.port==port}
        let correct=item?.channels==(port == 4 ? 0:2)
        let text=port==4 ? L("Controller"):L("Card {0}",port==2 ? "A":"B")
        return HStack(spacing:10) {
            Text(verbatim:"P\(port)").font(mono(13,.medium))
                .foregroundStyle(DeskColor.muted).frame(width:34,height:26)
                .background(DeskColor.raised,in:RoundedRectangle(cornerRadius:6))
            Text(text).font(.subheadline)
            Spacer(minLength:4)
            if let item {
                if correct {
                    Text(verbatim:item.bdf).font(mono(12))
                    if let version=item.probe["ProbeVersion"] {Text(verbatim:"v\(version)").font(mono(12))}
                } else {Text(L("Unsupported")).font(.caption)}
            } else { Text(L("Not detected")).font(.caption).foregroundStyle(DeskColor.muted) }
            Image(systemName:correct ? "checkmark.circle.fill":item == nil ? "minus.circle":"exclamationmark.circle")
                .foregroundStyle(correct ? DeskColor.accent:item == nil ? DeskColor.muted:DeskColor.amber)
        }.accessibilityElement(children:.combine)
    }

    private var recent: some View {
        PadPanel {
            Text(L("Recordings")).font(.headline)
            if let rec=owner.liveRecording {
                Button {history()} label:{
                    Label(L("History · {0} samples per input",rec.groups*2),systemImage:"memorychip")
                }
            }
            if let file=owner.lastContinuous {
                Button {open(file)} label:{Label(file.lastPathComponent,systemImage:"doc").lineLimit(1)}
            }
            if let last=owner.streamClip {
                Button {clip()} label:{Label(L("Last clip · {0} samples",last.frame.count),systemImage:"waveform")}
            }
        }.disabled(disabled)
    }

    private func exportBinding() {
        guard !disabled,canBind,let status=owner.devices.observation.status else {return}
        exporting=true
        Task {
            defer {exporting=false}
            do {
                let url=try await Task.detached {try PadBinding.export(status)}.value
                guard owner.devices.observation.status == status else {throw SD200Plan.changed}
                share=PadShare(url:url)
            } catch {owner.error=error.scopeDescription}
        }
    }

}

struct PadLabelStyle: LabelStyle {
    let iconOnly: Bool
    func makeBody(configuration:Configuration) -> some View {
        if iconOnly {Label(configuration).labelStyle(.iconOnly)}
        else {Label(configuration).labelStyle(.titleAndIcon).lineLimit(1)}
    }
}

private struct PadGuide: View {
    @Environment(\.dismiss) private var dismiss
    var body: some View {
        NavigationStack {
            List {
                step("1",L("Check the Thunderbolt 2 adapter"),L("This PXIe-8379 uses Thunderbolt 2. Use a powered chassis, a Thunderbolt 3 to 2 adapter and a Thunderbolt 2 cable. This path is unverified on iPad Pro."))
                step("2",L("Enable the driver"),L("On the iPad Pro, enable ScopeDesk in Settings → General → Drivers. The app and its PCI driver need matching signing profiles."))
                step("3",L("Verify the pair"),L("Check for one controller and two dual-input PXIe-5160 modules on ports 2 and 3. In the read-only build, export the port map for the same chassis on the development Mac."))
                step("4",L("Prepare cards"),L("Disconnect all signal, probe, trigger and external clock cables before setup. Keep the Thunderbolt cable connected. Wait until both cards pass before connecting signals."))
                step("5",L("Start Live"),L("Choose A, B or both and check the probe factors. Keep ScopeDesk in the foreground. Stop before disconnecting Thunderbolt."))
            }
            .navigationTitle(L("Connection guide")).navigationBarTitleDisplayMode(.inline)
            .toolbar {Button(L("Done")) {dismiss()}.accessibilityIdentifier("pad.guide.done")}
        }
    }
    private func step(_ number:String,_ title:String,_ detail:String) -> some View {
        HStack(alignment:.top,spacing:14) {
            Text(number).font(mono(15,.bold)).foregroundStyle(DeskColor.accent)
            VStack(alignment:.leading,spacing:6) {
                Text(title).font(.headline)
                Text(detail).font(.subheadline).foregroundStyle(DeskColor.muted)
            }
        }.padding(.vertical,8)
    }
}
