import SwiftUI

struct PadInspector: View {
    @ObservedObject var desk: DeskModel
    @State private var setupTask: Task<Void,Never>?

    var body: some View {
        ScrollView {
            VStack(alignment:.leading,spacing:18) {
                HStack {
                    Label(desk.plot.label,systemImage:desk.plot.icon).font(.headline)
                    Spacer()
                    if desk.frame.nominalClock {Text(L("Nominal clock")).foregroundStyle(DeskColor.amber).font(.caption)}
                }
                if desk.plot == .time {
                    horizontal
                    DeskDivider()
                    vertical
                    DeskDivider()
                    trigger
                    DeskDivider()
                    cursors
                    DeskDivider()
                }
                if desk.plot == .logic {DeskLogicControls(desk:desk,allowExamples:false)}
                else {
                    Picker(L("Analysis range"),selection:Binding(get:{desk.gate},set:desk.setGate)) {
                        ForEach(DeskGate.allCases,id:\.self) {Text(L($0.rawValue)).tag($0)}
                    }.pickerStyle(.segmented)
                    DeskAnalysisControls(desk:desk)
                }
                if let warning=desk.analysisError {
                    Text(warning).font(.caption).foregroundStyle(DeskColor.amber)
                }
            }.padding(18).font(.subheadline)
                .textFieldStyle(.roundedBorder).pickerStyle(.menu)
        }.scrollDismissesKeyboard(.interactively)
        .onDisappear {setupTask?.cancel()}
    }

    private var horizontal: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Text(L("Timebase"))
                Spacer()
                Text(desk.duration(desk.horizontalView.range.count,per:10)+"/div").font(mono(13))
                    .accessibilityIdentifier("pad.timebase")
            }
            HStack(spacing:8) {
                Button {desk.zoomTime(0.5)} label:{
                    Image(systemName:"minus.magnifyingglass").frame(minWidth:36,maxWidth:.infinity,minHeight:34)
                }.accessibilityLabel(L("Zoom out")).accessibilityIdentifier("pad.zoomOut")
                Button {desk.moveHorizontal(ScopeViewport(desk.horizontalView.bounds),panning:false)} label:{
                    Text(L("Fit")).lineLimit(1).minimumScaleFactor(0.8)
                        .frame(minWidth:36,maxWidth:.infinity,minHeight:34)
                }.accessibilityIdentifier("pad.fit")
                Button {desk.zoomTime(2)} label:{
                    Image(systemName:"plus.magnifyingglass").frame(minWidth:36,maxWidth:.infinity,minHeight:34)
                }.accessibilityLabel(L("Zoom in")).accessibilityIdentifier("pad.zoomIn")
            }.buttonStyle(.bordered)
            Button {
                setupTask?.cancel()
                setupTask=Task {await desk.setupOnce()}
            } label:{
                Label(L("Auto setup"),systemImage:"wand.and.stars").frame(maxWidth:.infinity,minHeight:32)
            }.disabled(desk.locked || desk.settingUp).buttonStyle(.bordered)
        }
    }

    private var vertical: some View {
        VStack(alignment:.leading,spacing:10) {
            Toggle(L("Stack channels"),isOn:$desk.stacked)
            ForEach(desk.channels,id:\.self) {name in
                HStack(spacing:12) {
                    Button {desk.selectInput(name)} label:{
                        HStack {
                            Circle().fill(DeskColor.trace(name)).frame(width:9,height:9)
                            Text(desk.inputLabel(name)).font(mono(14,.medium))
                            Spacer()
                            if let lane=Lane.make(desk).first(where:{$0.name==name}) {
                                Text(desk.divisionLabel(lane)).font(mono(12))
                            }
                        }.frame(minHeight:42).contentShape(Rectangle())
                    }.foregroundStyle(name == desk.primary ? DeskColor.trace(name):DeskColor.ink)
                    Button {desk.toggle(name)} label:{
                        Image(systemName:desk.hidden.contains(name) ? "eye.slash":"eye").frame(width:44,height:44)
                    }.accessibilityLabel(L("Show or hide {0}",desk.inputLabel(name)))
                }
            }
            if let lane=Lane.make(desk).first(where:{$0.name==desk.primary}) {
                HStack {
                    Text(desk.inputLabel(lane.name)).foregroundStyle(lane.color).font(mono(13,.medium))
                    Spacer()
                    Button(L("Auto")) {desk.vertical[lane.name]=nil}.frame(minHeight:44)
                    Stepper(L("Vertical scale"),onIncrement:{scale(lane,120)},onDecrement:{scale(lane,-120)}).labelsHidden()
                }
            }
            WaveformUnitPicker()
        }
    }
    private func scale(_ lane:Lane,_ delta:Double) {
        var settings=desk.vertical[lane.name] ?? .init()
        settings.zoom(delta:delta,division:lane.division)
        desk.vertical[lane.name]=settings
    }

    private var trigger: some View {
        VStack(alignment:.leading,spacing:10) {
            HStack {
                Label(L("Software trigger"),systemImage:"bolt.horizontal").font(.headline)
                Spacer()
                Toggle(L("Software trigger"),isOn:Binding(get:{desk.armed},set:{ enabled in
                    desk.armed=enabled
                    if enabled {desk.search()} else {desk.clearTrigger()}
                })).labelsHidden().disabled(desk.locked)
            }
            Picker(L("Trigger input"),selection:Binding(get:{desk.triggerChannel},set:desk.selectTriggerInput)) {
                ForEach(desk.frame.channels,id:\.self) {name in Text(desk.inputLabel(name)).tag(name)}
            }
            Picker(L("Mode"),selection:$desk.trigger.mode) {
                Text(L("Rising edge")).tag(TriggerSearch.Mode.rising)
                Text(L("Falling edge")).tag(TriggerSearch.Mode.falling)
                Text(L("Positive pulse")).tag(TriggerSearch.Mode.positivePulse)
                Text(L("Negative pulse")).tag(TriggerSearch.Mode.negativePulse)
            }.onChange(of:desk.trigger.mode) { _, _ in if desk.armed {desk.search()} }
            if let range=desk.triggerLevelRange,range.lowerBound<range.upperBound {
                HStack {
                    Text(L("Level"))
                    Spacer()
                    Text(desk.amplitude(desk.trigger.level,desk.triggerChannel)).font(mono(13))
                }
                Slider(value:$desk.trigger.level,in:range,onEditingChanged:{if !$0 && desk.armed {desk.search()}})
                    .accessibilityLabel(L("Trigger level"))
            }
            HStack {
                Text(L("Trigger position"))
                Spacer()
                Text(compact(desk.trigger.position*100,"%")).font(mono(13))
            }
            Slider(value:$desk.trigger.position,in:0...1,onEditingChanged:{if !$0 && desk.armed {desk.search()}})
                .accessibilityLabel(L("Trigger position"))
            Button(L("Find triggers")) {desk.armed=true;desk.search()}
                .buttonStyle(.bordered).disabled(desk.locked)
            if desk.armed {
                Text(L("{0} trigger matches",desk.totalMatches)).font(.footnote).foregroundStyle(DeskColor.muted)
                if desk.matches.count>1 {
                    Stepper(L("Match {0} of {1}",desk.matchIndex+1,desk.matches.count),
                            value:Binding(get:{desk.matchIndex},set:desk.show),in:0...desk.matches.count-1)
                }
            }
        }
    }

    private var cursors: some View {
        VStack(alignment:.leading,spacing:10) {
            Toggle(L("Cursors"),isOn:Binding(get:{desk.cursors},set:{if $0 != desk.cursors {desk.toggleCursor()}}))
                .accessibilityIdentifier("pad.cursors")
            if desk.cursors {
                Stepper("A   "+desk.xValue(desk.a),value:$desk.a,in:ClosedRange(desk.timeBounds))
                Stepper("B   "+desk.xValue(desk.b),value:$desk.b,in:ClosedRange(desk.timeBounds))
                Text("Δ   "+desk.duration(abs(desk.a-desk.b))).font(mono(14,.semibold))
                Button(L("Center cursors"),action:desk.placeCursors).buttonStyle(.bordered)
            }
        }
    }
}
