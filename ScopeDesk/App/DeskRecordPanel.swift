import SwiftUI

/// Replace the previous trace while the new file is checked. The counter
/// is local to the named pass. It never estimates remaining time or DMA.
struct DeskOpeningView:View {
    let opening:DeskRecordingOpen
    private func caption(_ step:SD200ReadStage) -> String {
        switch step {
        case .header:return L("Checking the recording and its receipts…")
        case .pages(let card,_,_):return L("Card {0} · verifying stored DMA pages",card)
        case .frames(let card,_,_):return L("Card {0} · verifying stream frames",card)
        case .conversion(let card,_,_):return L("Card {0} · checking levels by segment",card)
        case .decode:return L("Decoding the selected page…")
        case .measurements:return L("Computing page measurements…")
        }
    }

    var body:some View {
        TimelineView(.periodic(from:.now,by:0.15)) { _ in
            let state=opening.snapshot
            let elapsed=max(0,ProcessInfo.processInfo.systemUptime-opening.began)
            VStack(alignment:.leading,spacing:18) {
                HStack(spacing:10) {
                    Image(systemName:"doc.text.magnifyingglass")
                        .font(.title2).foregroundStyle(DeskColor.accent)
                    Text(state.cancelled ? L("Cancelling file check…"):L("Verifying recording"))
                        .font(.system(size:19,weight:.semibold))
                    Spacer()
                    Text(verbatim:String(format:"%.1f s",elapsed))
                        .font(mono(13)).foregroundStyle(DeskColor.muted)
                }
                HStack {
                    Image(systemName:"folder").foregroundStyle(DeskColor.muted)
                    Text(verbatim:state.checking ?? opening.name).font(mono(13,.medium)).lineLimit(1).truncationMode(.middle)
                    if let number=state.fileNumber {
                        Text(L("File {0} of {1}",number,opening.files)).font(.caption)
                    } else if opening.files>1 {Text(L("{0} selected files",opening.files)).font(.caption)}
                }
                VStack(alignment:.leading,spacing:8) {
                    HStack(spacing:6) {
                        Text(caption(state.stage))
                        Spacer(minLength:12)
                        if let n=state.count {
                            Text(verbatim:"\(n.done) / \(n.total)").font(mono(12,.medium))
                        }
                    }.font(.callout)
                    if let n=state.count {
                        ProgressView(value:Double(n.done),total:Double(n.total)).progressViewStyle(.linear)
                    } else {
                        ProgressView().progressViewStyle(.linear)
                    }
                }
                HStack(spacing:18) {
                    Text(L("Checking saved data only. Cancelling keeps the previous view."))
                        .foregroundStyle(DeskColor.muted).font(.callout)
                        .fixedSize(horizontal:false,vertical:true)
                    Spacer(minLength:0)
                    Button(L("Cancel opening")) {opening.requestStop()}
                        .keyboardShortcut(.cancelAction).disabled(state.cancelled)
                }
            }.padding(24).frame(width:535)
                .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
                .overlay(RoundedRectangle(cornerRadius:12).stroke(DeskColor.line))
        }
        .frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

/// A stopped controller is a result in its own right. Do not leave an old
/// waveform, export control or pending front-end setting on this screen.
struct DeskStartReportView:View {
    @ObservedObject var desk:DeskModel
    let report:DeskStartReport

    private func value(_ title:String,_ millivolts:Double,_ code:Int?,_ color:Color) -> some View {
        VStack(alignment:.leading,spacing:5) {
            Text(title).font(.system(size:13)).foregroundStyle(DeskColor.muted)
            Text(verbatim:String(format:"%.3f mV",millivolts))
                .font(mono(17)).foregroundStyle(color).lineLimit(1).minimumScaleFactor(0.8)
            if let code {Text(verbatim:"DAC " + String(code)).font(mono(12)).foregroundStyle(DeskColor.muted)}
        }.frame(maxWidth:.infinity,alignment:.leading)
    }

    var body:some View {
        let levels=report.levels
        let c=levels.comparator
        VStack(alignment:.leading,spacing:18) {
            HStack(spacing:12) {
                Image(systemName:"waveform.slash").font(.title2).foregroundStyle(DeskColor.amber)
                Text(report.status).font(.system(size:17,weight:.semibold)).fixedSize(horizontal:false,vertical:true)
            }
            HStack(spacing:8) {
                Text(verbatim:report.filename).textSelection(.enabled)
                Spacer()
                if levels.origin=="fixture" {Text(L("Test fixture")).foregroundStyle(DeskColor.amber)}
                Text(verbatim:"SD200 · "+report.cards+" · v"+String(levels.version))
            }.font(mono(12)).foregroundStyle(DeskColor.muted)
            DeskDivider()
            HStack {
                Label(L("Analog start · {0}{1} · {2} · {3} mV",levels.card,c.input,
                        c.rising ? "↑":"↓",Double(levels.levelUV)/1000),systemImage:"bolt.horizontal")
                Spacer()
                Text(L("Hysteresis width")+"  "+String(format:"%.3f mV",levels.spacingMV)).font(mono(12))
            }
            HStack(alignment:.top,spacing:16) {
                value(L("Requested level"),c.requestedMV,nil,DeskColor.ink)
                value(L("Trigger estimate"),levels.activeMV,c.rising ? c.highDAC:c.lowDAC,DeskColor.accent)
                value(L("Rearm estimate"),levels.rearmMV,c.rising ? c.lowDAC:c.highDAC,DeskColor.amber)
            }
            Text(L("These levels come from the saved calibration table. No input waveform was recorded."))
                .font(.callout).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            DeskDivider()
            HStack(spacing:12) {
                Button {desk.revealPreviousRecording()} label:{
                    Label(desk.serial==1 && desk.devices.back?.request.source != .file
                          ? L("Simulator"):L("Return to the previous trace"),systemImage:"waveform")
                }
                Spacer()
                Button {desk.configureAfterReport()} label:{
                    Label(L("Device settings"),systemImage:"slider.horizontal.3")
                }.buttonStyle(.borderedProminent)
            }.controlSize(.large).disabled(desk.locked)
        }
        .padding(24).frame(width:650)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:12))
        .overlay(RoundedRectangle(cornerRadius:12).stroke(DeskColor.line))
        .frame(maxWidth:.infinity,maxHeight:.infinity)
    }
}

/// Shortcuts use the same page reader as the inspector. A page number is
/// local to a section, so changing cards on a paired stream keeps its index.
struct DeskTimingPanel:View {
    let timing:DeskStreamTiming
    private var paired:Bool {timing.rows.count>1}

    private func rate(_ n:Int)->String {
        (Double(n)/1e6).formatted(.number.precision(.fractionLength(3)))
    }
    private func ms(_ n:Int)->String {
        (Double(n)/1000).formatted(.number.precision(.fractionLength(3)))+" ms"
    }
    private func legend(_ label:String,_ tint:Color)->some View {
        HStack(spacing:5) {
            RoundedRectangle(cornerRadius:2).fill(tint).frame(width:10,height:10)
            Text(label)
        }
    }

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label(L("Stream timing"),systemImage:"speedometer").font(.headline)
                Spacer()
                Text(L("Per card · MB/s")).font(.caption).foregroundStyle(DeskColor.muted)
            }
            if timing.simulation {
                Label(L("Simulated timing only."),systemImage:"info.circle").foregroundStyle(DeskColor.amber)
            }
            ForEach(timing.rows) { row in card(row) }
            HStack(spacing:16) {
                legend(L("Before read"),DeskColor.muted)
                legend(L("Other read time"),DeskColor.amber)
                legend(L("Bus master"),DeskColor.accent)
            }.font(.caption)
            Text(L("Payload excludes the first completed block and repeated bytes. The time bar covers the entire run, including waits."))
                .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            if paired {
                Text(L("The cards are timed independently. These rates do not establish sample alignment."))
                    .foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
        }
        .font(.system(size:12)).padding(17).frame(width:478,alignment:.leading)
        .foregroundStyle(DeskColor.ink).background(DeskColor.background)
        .textSelection(.enabled)
    }

    private func card(_ row:DeskStreamTiming.Row)->some View {
        let v=row.value
        return VStack(alignment:.leading,spacing:9) {
            HStack {
                Text(verbatim:row.id).font(mono(13,.bold)).foregroundStyle(DeskColor.background)
                    .frame(width:23,height:23)
                    .background(DeskColor.trace(row.id+"0"),in:RoundedRectangle(cornerRadius:5))
                Text(verbatim:"v\(v.version)   ·   ÷\(v.divisor)").font(mono(12,.semibold))
                if v.stoppedEarly { Text(L("Stopped early")).foregroundStyle(DeskColor.amber) }
                Spacer()
                Text(L("{0} DMA windows",v.frames)).foregroundStyle(DeskColor.muted)
            }
            if let actual=row.retained,let span=v.blockInterval {
                meter(L("Nominal"),row.nominal,DeskColor.muted)
                meter(L("DMA"),actual,DeskColor.trace(row.id+"0"))
                if let received=row.received {meter(L("Mac receive"),received,DeskColor.blue)}
                HStack {
                    Text(L("{0} block intervals · {1}",span.count,ms(row.span)))
                    Spacer()
                    Text(L("p95 · {0} µs",span.p95US))
                }.monospacedDigit()
            } else {
                meter(L("Nominal"),row.nominal,DeskColor.muted)
                Text(L("At least two completed blocks are needed to measure payload rate."))
                    .foregroundStyle(DeskColor.amber).fixedSize(horizontal:false,vertical:true)
            }
            if let rate=row.driverRate {
                meter(L("Driver cycle"),rate,DeskColor.holdMean)
                    .help(L("Retained bytes divided by driver time from preparation through restore. Excludes app work and disk I/O."))
            }
            Divider()
            HStack {
                Text(L("Last read · {0}",ms(v.lastEndUS)))
                Spacer()
                Text(L("Time left · {0}",ms(v.remainingUS)))
                    .foregroundStyle(v.remainingUS>0 ? DeskColor.ink:DeskColor.amber)
            }.monospacedDigit()
            let parts=L("Before read {0} · other read time {1} · bus master {2}",ms(row.preRead),ms(row.nonMaster),ms(row.master))
            GeometryReader { g in
                let unit=g.size.width/CGFloat(max(1,row.total))
                HStack(spacing:0) {
                    Rectangle().fill(DeskColor.muted).frame(width:unit*CGFloat(row.preRead))
                    Rectangle().fill(DeskColor.amber).frame(width:unit*CGFloat(row.nonMaster))
                    Rectangle().fill(DeskColor.accent).frame(width:unit*CGFloat(row.master))
                }.clipShape(Capsule())
            }.frame(height:8).help(parts).accessibilityElement(children:.ignore).accessibilityLabel(parts)
        }
        .padding(12).frame(maxWidth:.infinity,alignment:.leading)
        .background(DeskColor.panel,in:RoundedRectangle(cornerRadius:9))
    }

    private func meter(_ title:String,_ value:Int,_ color:Color)->some View {
        HStack(spacing:9) {
            Text(title).frame(width:76,alignment:.leading)
            GeometryReader { g in
                Capsule().fill(DeskColor.raised).overlay(alignment:.leading) {
                    Capsule().fill(color).frame(width:g.size.width*CGFloat(value)/CGFloat(timing.maximum))
                }
            }.frame(height:7).accessibilityHidden(true)
            Text(verbatim:rate(value)).font(mono(12,.medium)).frame(width:70,alignment:.trailing)
        }
        .accessibilityElement(children:.combine)
    }
}

private struct DeskTimingButton:View {
    let timing:DeskStreamTiming
    @State private var showing=false

    var body:some View {
        Button {showing=true} label:{
            Image(systemName:"speedometer").frame(width:25,height:25).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L("Stream timing")).accessibilityLabel(L("Stream timing"))
        .popover(isPresented:$showing,arrowEdge:.bottom) {DeskTimingPanel(timing:timing)}
    }
}

private struct DeskJointGroups:View {
    @ObservedObject var desk:DeskModel
    let view:DeskRecordDisplay
    let entries:[DeskJointHistory.Entry]
    let current:Int

    var body:some View {
        ViewThatFits(in:.horizontal) {
            row(detailed:true).fixedSize()
            row(detailed:false).fixedSize()
        }
        .frame(maxWidth:.infinity,alignment:.leading)
        .disabled(desk.locked)
        .help(L("Switch groups at the same segment and page. Each group was armed separately."))
    }

    private func row(detailed:Bool) -> some View {
        HStack(spacing:8) {
            Label(L("Saved groups"),systemImage:"rectangle.stack")
                .font(.system(size:12,weight:.medium)).foregroundStyle(DeskColor.muted)
            HStack(spacing:3) {
                ForEach(entries) { entry in
                    let on=entry.id==current
                    Button {desk.selectJointGroup(entry.id,from:view)} label:{
                        HStack(spacing:7) {
                            Text(verbatim:String(entry.id))
                                .font(.system(size:12,weight:.bold,design:.rounded))
                                .frame(width:17,height:17)
                                .background((on ? DeskColor.background:DeskColor.ink).opacity(0.13),in:Circle())
                            if detailed {Text(verbatim:entry.edgeLabel).font(mono(12,.medium))}
                        }
                        .padding(.horizontal,9).frame(height:26)
                        .foregroundStyle(on ? DeskColor.background:DeskColor.ink)
                        .background(on ? DeskColor.accent:Color.clear,in:RoundedRectangle(cornerRadius:6))
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("desk.record.group."+String(entry.id))
                    .accessibilityLabel(L("Group {0}",entry.id)+" · "+entry.edgeLabel)
                    .accessibilityAddTraits(on ? .isSelected:[])
                }
            }.padding(2).background(DeskColor.well,in:RoundedRectangle(cornerRadius:8))
            if !detailed,let entry=entries.first(where:{$0.id==current}) {
                Text(verbatim:entry.edgeLabel).font(mono(12,.medium))
            }
        }
    }
}

struct DeskRecordPanel:View {
    @ObservedObject var desk:DeskModel
    let view:DeskRecordDisplay

    var body:some View {
        if let h=desk.sdDuoHistory,h.entries.count>1,let n=h.current(desk.sdRecording) {
            DeskDuoRunPicker(history:h,current:n) { turn in
                guard desk.recordingDisplay==view,desk.sdDuoHistory==h else {return}
                desk.openSD200(duoRound:turn)
            }
            .disabled(desk.locked)
        }
        if let history=desk.sdJointHistory,history.entries.count>1,
           let current=history.current(desk.sdRecording) {
            DeskJointGroups(desk:desk,view:view,entries:history.entries,current:current)
        }
        HStack(spacing:12) {
            if view.sections.count>1 {sections}
            if view.paired {
                HStack(spacing:2) {
                    ForEach(view.modes,id:\.self) { mode in
                        Button {desk.displayRecord(view,mode)} label:{
                            Text(mode.title).font(.system(size:11.5,weight:.medium))
                                .padding(.horizontal,9).frame(height:25)
                                .foregroundStyle(view.mode==mode ? DeskColor.background:DeskColor.ink)
                                .background(view.mode==mode ? DeskColor.accent:Color.clear,in:RoundedRectangle(cornerRadius:5))
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain).help(explain(mode))
                        .accessibilityAddTraits(view.mode==mode ? .isSelected:[])
                    }
                }.padding(2).background(DeskColor.well,in:RoundedRectangle(cornerRadius:7)).fixedSize()
                if view.mode == .millivolts || view.mode == .inputs {
                    let label=view.mode == .millivolts ? L("Voltage and order unverified"):L("Sample order unverified")
                    ViewThatFits(in:.horizontal) {
                        Text(label).fixedSize()
                        Image(systemName:"info.circle").accessibilityLabel(label)
                    }
                    .font(.caption).foregroundStyle(DeskColor.muted).help(label)
                } else if view.mode==nil {
                    Text(L("Inspector settings")).font(.caption).lineLimit(1).foregroundStyle(DeskColor.muted)
                }
            }
            Spacer(minLength:0)
            if let item=desk.sdRecording,DeskAperture.accepts(item) {
                DeskApertureButton(desk:desk,source:item).id(view.pageID)
            }
            if let item=desk.sdRecording,DeskBufferTones.supports(item) {
                DeskBufferToneButton(recording:item).id(view.pageID)
            }
            if view.fullPairs && view.clock {referenceZoom}
            if let timing=view.timing {DeskTimingButton(timing:timing).id(view.pageID)}
            if view.total>1 {pages}
        }
        .frame(height:31)
        .controlSize(.small)
        .disabled(desk.locked)
    }

    private var referenceZoom:some View {
        let current=desk.bufferSpan
        let note=L("Sample order and timebase are unverified. Near a page boundary the reference may be off center.")
        return Menu {
            Section(L("Nominal span at reference")) {
                ForEach(FullRateSpan.allCases,id:\.rawValue) { span in
                    let text=String(span.rawValue)+" ns"
                    Button {desk.focusBuffer(span,from:view)} label:{
                        if current==span {Label(text,systemImage:"checkmark")}
                        else {Text(verbatim:text)}
                    }
                }
            }
            Divider()
            Button(L("Full page")) {desk.resetBufferWindow(from:view)}
                .disabled(desk.viewport.travel==0)
        } label:{
            HStack(spacing:4) {
                Image(systemName:current==nil ? "plus.magnifyingglass":"minus.magnifyingglass")
                Text(verbatim:String(current?.rawValue ?? 20)+" ns").font(mono(11,.medium))
            }.foregroundStyle(current == nil ? DeskColor.ink:DeskColor.accent)
        } primaryAction:{
            if current==nil {desk.focusBuffer(.ns20,from:view)}
            else {desk.resetBufferWindow(from:view)}
        }
        .fixedSize()
        .help((current==nil ? L("Show 20 ns at the reference using input pairs and nominal timing."):L("Full page"))+" "+note)
        .accessibilityLabel(current==nil ? L("Zoom to record reference"):L("Full page"))
        .disabled(desk.match != nil)
    }

    private func explain(_ mode:DeskRecordDisplay.Mode) -> String {
        switch mode {
        case .raw:return L("Show the original ADC codes by column and group index.")
        case .inputs:
            return view.streamPairs
                ? L("Pair L0/L2 and L1/L3 using nominal timing. Order within a group is unverified.")
                : L("Pair L0/L1 and L2/L3 using nominal timing. Order within a group is unverified.")
        case .millivolts:return L("Use this recording’s calibration table and nominal timing. External voltage and sample order are unverified.")
        }
    }

    @ViewBuilder private var sections:some View {
        if view.sections.count<=2 {
            Picker(L("Recording section"),selection:Binding(get:{view.section},set:{desk.selectRecord($0,from:view)})) {
                ForEach(view.sections,id:\.self) {name in Text(verbatim:view.label(name)).tag(name)}
            }
            .labelsHidden().pickerStyle(.segmented)
            .frame(width:view.segmentCard == nil ? 96:224)
        } else {
            Menu {
                ForEach(view.sections,id:\.self) {name in
                    Button {desk.selectRecord(name,from:view)} label:{
                        if name==view.section {Label(view.label(name),systemImage:"checkmark")} else {Text(verbatim:view.label(name))}
                    }
                }
            } label:{
                Label(view.label(view.section),systemImage:"rectangle.stack")
            }.fixedSize().help(L("Recording section"))
        }
    }

    private var pages:some View {
        HStack(spacing:4) {
            Button {desk.seekRecord(page:view.reference,from:view)} label:{
                Image(systemName:view.streaming ? "backward.end.fill":"scope")
                    .frame(width:25,height:25).contentShape(Rectangle())
            }
            .help(view.streaming ? L("Return to the first page"):L("Return to the reference page"))
            .accessibilityLabel(view.streaming ? L("Return to the first page"):L("Return to the reference page"))
            .disabled(view.reference==view.number)
            Button {desk.seekRecord(page:view.number-1,from:view)} label:{
                Image(systemName:"chevron.left").frame(width:24,height:25).contentShape(Rectangle())
            }.disabled(view.number<=1).help(L("Previous page")).accessibilityLabel(L("Previous page"))
            Text(verbatim:"\(view.number) / \(view.total)").font(mono(11,.medium))
                .foregroundStyle(DeskColor.muted).fixedSize()
                .help(L("Page within this recording section"))
            Button {desk.seekRecord(page:view.number+1,from:view)} label:{
                Image(systemName:"chevron.right").frame(width:24,height:25).contentShape(Rectangle())
            }.disabled(view.number>=view.total).help(L("Next page")).accessibilityLabel(L("Next page"))
        }.buttonStyle(.plain).fixedSize()
    }
}
