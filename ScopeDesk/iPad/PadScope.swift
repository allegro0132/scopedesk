import SwiftUI

struct PadScope: View {
    @ObservedObject var desk: DeskModel
    let title: String
    var example=false
    let back: (() -> Void)?
    @State private var showPanel=true
    @State private var inspector=false
    @State private var results=false
    @State private var share: PadShare?
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts

    private var hasResults: Bool {
        desk.plot == .logic || desk.plot == .audio || desk.plot.radio || desk.plot.signal || desk.plot.meter
    }
    var body: some View {
        GeometryReader {proxy in
            let width=proxy.size.width
            let wide=width>=1000 && width>proxy.size.height && proxy.size.height>480
            VStack(spacing:0) {
                header(wide:wide,narrow:width<625)
                DeskDivider()
                HStack(spacing:0) {
                    VStack(spacing:0) {
                        plots.zIndex(1)
                        switch desk.plot {
                        case .time: TimePlot(desk:desk)
                        case .logic: LogicPlot(desk:desk)
                        default: AnalysisPlot(desk:desk)
                        }
                        if proxy.size.height>440 {
                            DeskDivider()
                            measurements
                        }
                    }.frame(maxWidth:.infinity,maxHeight:.infinity).background(DeskColor.well)
                    if wide && showPanel {
                        DeskDivider(vertical:true)
                        PadInspector(desk:desk).frame(width:width<1160 ? 302:336).background(DeskColor.panel)
                    }
                }
            }
        }
        .task(id:desk.key) {
            if desk.current == nil {await desk.refreshForView()}
        }
        .sheet(isPresented:$inspector) {
            NavigationStack {
                PadInspector(desk:desk).background(DeskColor.panel)
                    .navigationTitle(L("Controls")).navigationBarTitleDisplayMode(.inline)
                    .toolbar {Button(L("Done")) {inspector=false}.accessibilityIdentifier("pad.inspector.done")}
            }.presentationDetents([.medium,.large])
        }
        .sheet(isPresented:$results) {
            NavigationStack {
                GeometryReader {proxy in
                    ScrollView(.horizontal) {
                        table.frame(width:max(proxy.size.width,870),height:proxy.size.height,alignment:.topLeading)
                    }
                }.background(DeskColor.panel).navigationTitle(desk.plot.label)
                .navigationBarTitleDisplayMode(.inline).toolbar {
                    Button(L("Done")) {results=false}.accessibilityIdentifier("pad.results.done")
                }
            }.presentationDetents([.medium,.large])
        }
        .onChange(of:desk.exportURL) { _, url in
            if let url {share=PadShare(url:url);desk.exportURL=nil}
        }
        .sheet(item:$share) {PadShareView(item:$0)}
        .alert("ScopeDesk",isPresented:Binding(get:{desk.error != nil},set:{if !$0 {desk.error=nil}})) {
            Button(L("OK")) {desk.error=nil}
        } message:{Text(desk.error ?? "")}
    }

    private func header(wide:Bool,narrow:Bool) -> some View {
        HStack(spacing:narrow ? 2:12) {
            if let back {
                Button {desk.stop();back()} label:{
                    Label(PadNavigation.home,systemImage:"chevron.backward").frame(minWidth:44,minHeight:44)
                }.labelStyle(PadLabelStyle(iconOnly:narrow)).disabled(desk.busy && !desk.running)
                    .accessibilityIdentifier("pad.back")
            } else {PulseMark().frame(width:30,height:26)}
            Text(title).font(.headline).lineLimit(1).truncationMode(.middle)
                .foregroundStyle(example ? DeskColor.amber:DeskColor.ink)
            Spacer(minLength:0)
            if example {
                Button {
                    if desk.running {desk.stop()} else {desk.acquire(loop:true)}
                } label:{
                    Image(systemName:desk.running ? "stop.fill":"play.fill").frame(width:44,height:44)
                }.disabled(desk.locked && !desk.running)
                .accessibilityLabel(desk.running ? L("Stop"):L("Run example"))
                .accessibilityIdentifier("pad.run")
            }
            if hasResults {
                Button {results=true} label:{Image(systemName:"tablecells").frame(width:44,height:44)}
                    .accessibilityLabel(L("Results")).accessibilityIdentifier("pad.results")
            }
            exports
            Button {
                if wide {showPanel.toggle()} else {inspector=true}
            } label:{Image(systemName:wide ? "sidebar.right":"slider.horizontal.3").frame(width:44,height:44)}
                .accessibilityLabel(L("Controls")).accessibilityIdentifier("pad.inspector")
        }
        .imageScale(.large).padding(.horizontal,narrow ? 6:16).frame(minHeight:56)
        .background(DeskColor.panel)
    }

    private var exports: some View {
        Menu {
            Text(L("Analysis range")+" · "+sampleCountText(desk.gateRange.count))
            Button(L("Waveform (.scope)")) {desk.export(.snapshot)}.accessibilityIdentifier("pad.snapshot")
            Button("CSV") {desk.export(.csv)}
            Button("NumPy (.npy)") {desk.export(.npy)}
            Button(L("Report (.json)")) {desk.export(.report)}
            if desk.plot == .logic {Button(L("Decoded events (.csv)")) {desk.export(.decoded)}}
            if desk.plot == .spectrum {Button("FFT (.csv)") {desk.export(.spectrum)}}
            if desk.plot == .audio {Button("WAV") {desk.export(.wav)}}
        } label:{Image(systemName:"square.and.arrow.up").frame(width:44,height:44)}
            .accessibilityLabel(L("Export")).accessibilityIdentifier("pad.export").disabled(desk.locked)
    }

    private var plots: some View {
        ViewThatFits(in:.horizontal) {
            plotStrip(icons:true).fixedSize(horizontal:true,vertical:false)
            plotStrip(icons:false).fixedSize(horizontal:true,vertical:false)
            ScrollView(.horizontal,showsIndicators:false) {
                plotStrip(icons:true)
            }.scrollBounceBehavior(.basedOnSize,axes:.horizontal)
        }.frame(maxWidth:.infinity,minHeight:49,alignment:.leading)
    }

    private func plotStrip(icons:Bool) -> some View {
        HStack(spacing:icons ? 6:4) {
            ForEach(DeskPlot.allCases,id:\.self) {plot in
                let selected=plot==desk.plot
                Button {desk.selectPlot(plot)} label:{
                    HStack(spacing:5) {
                        if icons {Image(systemName:plot.icon)}
                        Text(plot.label).lineLimit(1)
                    }
                    .font(.subheadline.weight(.medium)).padding(.horizontal,icons ? 10:9)
                    .frame(minWidth:44,minHeight:36)
                    .foregroundStyle(selected ? DeskColor.accent:DeskColor.muted)
                    .background(selected ? DeskColor.accent.opacity(0.12):.clear,in:RoundedRectangle(cornerRadius:9))
                    .frame(height:49).contentShape(Rectangle())
                }
                .buttonStyle(.plain).disabled(!desk.canSelectPlot(plot))
                .opacity(desk.canSelectPlot(plot) ? 1:0.4)
                .accessibilityAddTraits(selected ? .isSelected:[])
                .accessibilityIdentifier("pad.plot."+plot.rawValue)
            }
        }.padding(.horizontal,10)
    }

    private var measurements: some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:24) {
                ForEach(desk.channels,id:\.self) { name in
                    let selected=name==desk.primary
                    let color=DeskColor.trace(name)
                    Button {desk.selectInput(name)} label:{
                        let probe=desk.adcScale(name)?.probeFactor==10 ? " · 10×":""
                        Text(desk.inputLabel(name)+probe).font(mono(15,.semibold))
                            .foregroundStyle(color).padding(.horizontal,12).frame(minHeight:36)
                            .background(color.opacity(selected ? 0.18:0.04),in:RoundedRectangle(cornerRadius:8))
                            .overlay(RoundedRectangle(cornerRadius:8).stroke(selected ? color:Color.clear))
                            .frame(minHeight:44)
                    }.opacity(desk.hidden.contains(name) ? 0.5:1)
                    .accessibilityAddTraits(selected ? .isSelected:[])
                    .accessibilityIdentifier("pad.input."+name)
                }
                if let m=desk.stats[desk.primary] {
                    let scale=desk.adcScale(desk.primary)
                    let choice=scale?.resolved(preference) ?? preference
                    let unit=scale == nil ? desk.page.unit(desk.primary):choice.rawValue
                    let conversion=scale?.conversion(choice) ?? TriggerScale.Conversion(gain:1,offset:0)
                    metric(L("Pk-pk"),compact(m.peakToPeak*conversion.gain,unit))
                    metric(L("RMS"),compact(conversion.rms(m.rms,mean:m.mean),unit))
                    metric(L("Mean"),compact(conversion.display(m.mean),unit))
                    if desk.frame.intervalS != nil {
                        let notice=DeskPeriodNotice.warning(m,timed:desk.frame.nominalClock)
                        metric(L("Frequency"),notice?.title ?? compact(m.frequencyHz,"Hz"))
                            .foregroundStyle(notice == nil ? DeskColor.ink:DeskColor.amber)
                            .accessibilityHint(notice?.reason ?? "")
                    }
                }
                metric(L("Analysis range"),sampleCountText(desk.gateRange.count))
            }.padding(.horizontal,16).frame(minHeight:66)
        }.scrollBounceBehavior(.basedOnSize,axes:.horizontal).background(DeskColor.panel)
    }

    private func metric(_ key:String,_ value:String) -> some View {
        VStack(alignment:.leading,spacing:3) {
            Text(key).font(.caption).foregroundStyle(DeskColor.muted)
            Text(value).font(mono(14,.semibold))
        }.accessibilityElement(children:.combine)
    }

    @ViewBuilder private var table: some View {
        if desk.plot == .logic {LogicEvents(desk:desk)}
        else if desk.plot == .audio {AudioTable(desk:desk)}
        else if desk.plot.radio {RadioTable(desk:desk)}
        else if desk.plot.signal {SignalReadouts(desk:desk)}
        else if desk.plot.meter {MeterTable(desk:desk)}
    }
}
