import SwiftUI

/// Navigation never modifies instrument settings, including when a recorded
/// clock differs from the current acquisition plan.
struct PlaybackBar: View {
    @ObservedObject var model: ScopeModel
    let playback: Playback

    var body: some View {
        Group {
            switch playback {
            case .dma(let data):
                HStack(spacing:12) {
                    Picker("Board and Segment",selection:Binding(get:{ data.label },set:{ model.select(data,id:$0) })) {
                        ForEach(data.available,id:\.self) { id in Text(id).tag(id) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    .help("Select a board and segment. Switching verifies the report and raw file")
                    Text(data.pattern ? "ADC Internal Pattern" : "ADC Normal Mode")
                        .foregroundStyle(data.pattern ? Color.orange : Color.cyan)
                    if let bias=data.biasChannel { Text("Offset \(bias) +512") }
                    Spacer()
                    if let d=data.sharedIntervalDelta {
                        Button("Dual-board Comparison") { model.compare(data,record:data.record) }
                            .help("Plot the same segment from A and B on a shared code scale, each with its reference at zero")
                        Text("Interval difference \(d) counts").foregroundStyle(.cyan)
                            .help("B reference interval minus A reference interval. Matching trigger intervals do not establish matching sample phase.")
                    }
                    if let position=data.position {
                        Text("÷\(String(position.divisor)) · \(position.groups) groups · \(position.hasTDC ? "TDC" : "coarse timing")")
                            .help("Trimmed using NI timestamp estimates. Reference at n = \(position.referenceGroup), uncalibrated")
                    } else if let blocks=data.streamBlockCount {
                        Text("\(blocks) windows · \(data.values.count/4) groups · ÷1250")
                            .help("One arm. Each 256-byte overlap verified against raw data. Capture stops after the last window. Boards run independently.")
                    } else if let positions=data.activeProgress {
                        Text("Capturing · 2048 groups · ÷250")
                            .help("Three write positions within one arm: " + positions.map(String.init).joined(separator:" → ") + " bytes. Continuous streaming is unverified.")
                    } else {
                        Text("\(data.values.count) words · signed 10-bit")
                    }
                    Image(systemName:"checkmark.shield").foregroundStyle(.green).help("SHA-256 verified")
                }
            case .paired(let pair):
                HStack(spacing:12) {
                    Picker("Compare Segment",selection:Binding(get:{ pair.a.record },set:{ model.compare(pair.a,record:$0) })) {
                        Text("Segment 1").tag(1)
                        Text("Segment 2").tag(2)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    Button("A Only") { model.select(pair.a,id:pair.a.label) }
                    Button("B Only") { model.select(pair.b,id:pair.b.label) }
                    Spacer()
                    Label("A",systemImage:"line.diagonal").foregroundStyle(.cyan)
                    Label("B",systemImage:"line.diagonal").foregroundStyle(.yellow)
                    Text("÷\(String(pair.divisor)) · Interval difference \(pair.delta) counts")
                        .help("Aligned to each board's reference position. Sample phase is uncalibrated. Both traces use the same code scale.")
                    Image(systemName:"checkmark.shield").foregroundStyle(.green).help("Dual-board events and all four segments verified")
                }
            case .depth(let page):
                let file=page.file
                HStack(spacing:10) {
                    Button {model.select(page,number:page.number-1)} label: {Image(systemName:"chevron.left")}
                        .disabled(page.number==1).help("Previous Page")
                    Picker("Page",selection:Binding(get:{page.number},set:{model.select(page,number:$0)})) {
                        ForEach(1...file.pages,id:\.self) { n in Text("\(n) / \(file.pages)").tag(n) }
                    }.fixedSize().labelsHidden()
                    Button {model.select(page,number:page.number+1)} label: {Image(systemName:"chevron.right")}
                        .disabled(page.number==file.pages).help("Next Page")
                    Button("Reference Point") {model.select(page,number:file.referencePage)}
                    if let b=page.peer {
                        Button("A Only") {model.select(file,number:page.number)}
                        Button("B Only") {model.select(b,number:page.number)}
                        Button("Export Full Segment") {model.exportDepthPair(page)}
                            .help("Export the full matching segment from both boards to one CSV, retaining each board's original group numbers")
                    } else {
                        Button("Dual-board Comparison") {model.compare(page)}
                            .help("Verify and open the matching deep record from the other board in this directory")
                        Text("\(file.report.label) · \(file.report.groups) groups")
                            .help("688 windows. 1,280,000 groups before reference and 1,359,936 after. Timebase and channels are uncalibrated.")
                    }
                    if file.report.origin=="fixture" {Text("Fixture Data").foregroundStyle(.orange)}
                    Spacer()
                    Image(systemName:"checkmark.shield").foregroundStyle(.green)
                        .help("Verified all four short windows, 687 overlaps, DMA state and segment digest")
                }
            case .stream(let page):
                HStack(spacing:10) {
                    let file=page.file,r=file.report
                    Button {model.select(file,number:page.number-1)} label: {Image(systemName:"chevron.left")}
                        .disabled(page.number==1).help("Previous Page")
                    Picker("Page",selection:Binding(get:{page.number},set:{model.select(file,number:$0)})) {
                        ForEach(1...file.pages,id:\.self) {n in Text("\(n) / \(file.pages)").tag(n)}
                    }.fixedSize().labelsHidden()
                    Button {model.select(file,number:page.number+1)} label: {Image(systemName:"chevron.right")}
                        .disabled(page.number==file.pages).help("Next Page")
                    Text("Board \(r.card) · \(r.logicalWindows) windows · \(r.groups) groups")
                        .help("Received \(r.frames) DMA windows with \(r.groups) groups after deduplicating reads and overlaps")
                        .help("Divisor ÷\(String(r.divisor)). Up to 32 windows per page, with group numbers in onboard order.")
                    if r.origin=="fixture" {Text("Fixture Data").foregroundStyle(.orange)}
                    if r.stoppedEarly {Text("Stopped Early").foregroundStyle(.orange)}
                    Spacer()
                    Button("Export Full CSV") {model.exportStream(file)}
                    Image(systemName:"checkmark.shield").foregroundStyle(.green)
                        .help("Verified DMA state per window, \(r.stats.matches) overlaps, file digest and stop state")
                }
            case .capture(let page):
                CaptureNavigator(model:model,page:page)
            }
        }.font(.callout).monospacedDigit().disabled(model.busy)
    }
}

private struct CaptureNavigator: View {
    @ObservedObject var model: ScopeModel
    let page: CapturePage
    @State private var record = ""
    @State private var number = ""

    private func jump(_ toRecord: Bool) {
        defer { record=""; number="" }
        let rawRecord=toRecord ? record : String(page.record)
        let rawPage=toRecord ? "1" : number
        guard let r=Int(rawRecord), let p=UInt64(rawPage), (1...page.summary.records).contains(r),
              (1...page.pages).contains(p) else {
            model.message="Record or page number out of range"
            return
        }
        if r != page.record || p != page.number { model.select(page,record:r,number:p) }
    }

    var body: some View {
        let header=page.summary.header
        let event=page.summary.selectedTrigger
        HStack(spacing:7) {
            Text(header.origin == .fixture ? "Fixture File" : "Capture File")
                .foregroundStyle(header.origin == .fixture ? Color.orange : Color.cyan)
            if header.settings.mode == .finite {
                Text("Segment")
                TextField(String(page.record),text:$record)
                    .frame(width:58).onSubmit { jump(true) }.help("Enter a segment number and press Return")
                Text("/ \(page.summary.records)")
                Stepper("Select Segment",value:Binding(get:{ page.record },set:{ model.select(page,record:$0,number:1) }),
                        in:1...max(1,page.summary.records)).labelsHidden()
            } else {
                Text("Continuous · \(page.summary.blocks) blocks")
            }
            if page.pages>1 {
                Text("Page")
                TextField(String(page.number),text:$number)
                    .frame(width:58).onSubmit { jump(false) }.help("Enter a page number and press Return")
                Text("/ \(page.pages)")
                Stepper("Select Page",value:Binding(get:{ page.number },set:{ model.select(page,record:page.record,number:$0) }),
                        in:UInt64(1)...page.pages).labelsHidden()
            }
            Spacer()
            if let skew=event?.correctedSkewTicks {
                Text("Corrected difference \(skew) ticks").help("Absolute difference between both board timestamps after phase correction")
            }
            if let event {
                Image(systemName:"clock").help(event.ticks.keys.sorted().map {
                    "\($0)  \(event.ticks[$0]!) tick"
                }.joined(separator:"\n"))
            }
            Text(metric(header.rateHz,"S/s")).help("Sample rate recorded in the capture file")
            Image(systemName:"checkmark.shield").foregroundStyle(.green).help("SHA-256 verified")
        }.lineLimit(1).controlSize(.small)
        .onChange(of:model.source) { _ in record="";number="" }
    }
}

struct CodeOverview: View {
    let playback: Playback
    let traces: [CodeTrace]
    @Binding var zoom: Double
    @Binding var pan: Double
    @State private var cursor: Int?

    private var pair:(firstA:Int,firstB:Int,zero:Int)? {
        if case .paired(let p)=playback {return (p.firstA,p.firstB,1024)}
        if case .depth(let p)=playback,let b=p.peerGroup {return (p.firstGroup,b,p.referenceIndex)}
        return nil
    }
    private var referenceIndex:Int? {
        if case .depth(let p)=playback {return p.referenceIndex}
        if case .dma(let d)=playback {return d.position == nil ? nil:1024}
        return pair == nil ? nil:1024
    }
    private var isDMA: Bool {
        if playback.pagedCodes {return true}
        if case .dma = playback { return true }
        return false
    }
    private var total: Int { traces.first?.data.count ?? 0 }
    private var visible: Range<Int> {
        let count=max(1,min(total,Int(ceil(Double(total)/max(zoom,1)))))
        let start=Int(Double(max(total-count,0))*max(0,min(1,pan)))
        return start..<min(total,start+count)
    }
    private func position(_ i: Int) -> String {
        String(playback.first+UInt64(i))
    }
    private func traceTint(_ i: Int) -> Color {
        if !isDMA { return traceColor(traces[i].name) }
        return traceColor(ScopeSettings.names[i%4])
    }

    @State private var measuring=false
    @State private var selection:RawMarkers?
    @State private var measurementCard=0

    private var markers:RawMarkers? {
        guard measuring else {return nil}
        return selection?.fitted(to:visible) ?? RawMarkers.initial(in:visible)
    }

    private func move(_ handle:RawMarkers.Handle,_ point:Int) {
        guard visible.contains(point), var current=markers else {return}
        switch handle {
        case .first: current.first=point
        case .second: current.second=point
        }
        selection=current
    }

    var body: some View {
        let range=visible
        VStack(spacing:11) {
            ZStack {
                Color(white:0.052)
                VStack(spacing:0) {
                    if pair != nil {
                        ForEach(0..<4,id:\.self) { i in
                            CodePlot(trace:traces[i],tint:.cyan,visible:range,other:traces[i+4])
                            if i<3 {Divider()}
                        }
                    } else {
                        ForEach(traces.indices,id:\.self) { i in
                            CodePlot(trace:traces[i],tint:traceTint(i),visible:range)
                            if i<traces.count-1 { Divider() }
                        }
                    }
                }
                GeometryReader { proxy in
                    let size=proxy.size
                    if let index=referenceIndex, range.contains(index) {
                        let reference=Double(index-range.lowerBound)/Double(max(1,range.count-1))*size.width
                        Path { p in
                            p.move(to:CGPoint(x:reference,y:0))
                            p.addLine(to:CGPoint(x:reference,y:size.height))
                        }.stroke(.orange,style:StrokeStyle(lineWidth:1,dash:[3,4]))
                        Text("Estimated Reference").font(.caption2.bold()).foregroundStyle(.orange)
                            .padding(2).background(.black.opacity(0.75))
                            .position(x:min(size.width-28,max(28,reference)),y:12)
                    }
                    if let marks=markers {
                        RawCursorOverlay(marks:marks,visible:range,move:move)
                    } else if let cursor, range.contains(cursor) {
                        let fraction=Double(cursor-range.lowerBound)/Double(max(1,range.count-1))
                        Path { p in
                            p.move(to:CGPoint(x:fraction*size.width,y:0))
                            p.addLine(to:CGPoint(x:fraction*size.width,y:size.height))
                        }.stroke(.white.opacity(0.7),style:StrokeStyle(lineWidth:1,dash:[4,3]))
                    }
                    Color.clear.contentShape(Rectangle())
                        .onContinuousHover { phase in
                            switch phase {
                            case .active(let point):
                                let fraction=max(0,min(1,point.x/max(1,size.width)))
                                cursor=range.lowerBound+Int((fraction*CGFloat(max(0,range.count-1))).rounded())
                            case .ended: cursor=nil
                            }
                        }
                        .allowsHitTesting(!measuring)
                }
            }.frame(maxWidth:.infinity,maxHeight:.infinity).clipShape(RoundedRectangle(cornerRadius:7))
            HStack(spacing:8) {
                if let marks=markers {
                    RawCursorBar(marks:marks,visible:range,paired:pair != nil,card:$measurementCard,
                                 position:{i in pair == nil ? position(i):String(i-(pair?.zero ?? 0))},move:move)
                } else if let p=pair {
                    if let cursor, range.contains(cursor) {
                        Text("Relative group \(cursor-p.zero)")
                        Spacer()
                        Text("A group \(p.firstA+cursor)").foregroundStyle(.cyan)
                        Text("B group \(p.firstB+cursor)").foregroundStyle(.yellow)
                    } else {
                        Text("Relative group \(String(range.lowerBound-p.zero))")
                        Spacer()
                        Text("Estimated reference at zero · Shared code scale per row · Sample phase uncalibrated").foregroundStyle(.secondary)
                        Spacer()
                        Text(String(range.upperBound-p.zero-1))
                    }
                } else if let cursor, range.contains(cursor) {
                    Text((isDMA ? "n = " : "Sample ") + position(cursor))
                    ForEach(traces.indices,id:\.self) { n in
                        Spacer()
                        let label=isDMA ? "[\(4*(Int(playback.first)+cursor)+n)]" : traces[n].name
                        Text("\(label)  \(traces[n].data[cursor])").foregroundStyle(traceTint(n))
                    }
                } else {
                    Text((isDMA ? "n = " : "Sample ") + position(range.lowerBound))
                    Spacer()
                    Text(isDMA ? "Grouped by word index · Channel and timebase unverified" : "Move the pointer to read each channel's code")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(position(max(0,range.upperBound-1)))
                }
            }.font(.system(.caption,design:.monospaced)).lineLimit(1)
            HStack {
                Toggle("Dual Cursors",isOn:$measuring).toggleStyle(.button).disabled(range.isEmpty)
                    .help("Drag X1 and X2 or step by sample to measure raw codes within the selection")
                Label("Zoom",systemImage:"magnifyingglass")
                Slider(value:$zoom,in:1...max(1.01,min(1000,Double(total)/8))).disabled(total<=8)
                Text("Position")
                Slider(value:$pan,in:0...1).disabled(range.count==total)
                if case .depth(let page)=playback, let focus=page.referenceFocus {
                    Button("Zoom to Reference") {zoom=focus.zoom;pan=focus.pan}
                        .help("Show the 2048 groups from the original short window, starting 1024 groups before reference")
                }
                Button("Reset") { zoom=1;pan=0;selection=nil }
            }.controlSize(.small)
            if let marks=markers {
                RawCursorReadings(traces:traces,marks:marks,dma:isDMA,paired:pair != nil,card:measurementCard)
            } else if pair != nil {
                PairReadings(traces:traces,index:cursor.flatMap { range.contains($0) ? $0 : nil })
            } else {
                CodeReadings(traces:traces,isDMA:isDMA)
            }
        }
        .onChange(of:range) { updated in cursor=nil;selection=selection?.fitted(to:updated) }
        .onChange(of:playback.title) { _ in cursor=nil;selection=nil;measurementCard=0 }
        .onChange(of:measuring) { _ in cursor=nil;selection=nil }
    }
}


/// View updates may be skipped. The reader separately retains and verifies all windows.
struct StreamPreview:View {
    let mailbox:PreviewMailbox
    let stop:StreamStop?
    @State private var stopping=false
    @State private var frame:ScopeUpdate?
    @State private var traces=[CodeTrace]()

    var body:some View {
        VStack(alignment:.leading,spacing:12) {
            HStack {
                Label("Stream Preview",systemImage:"waveform.path").font(.headline)
                if let f=frame {
                    Text("Board \(f.card)  ·  Window \(f.index+1)/\(f.target)").monospacedDigit()
                    Spacer()
                    Text("Onboard write pointer \(f.progress) B").foregroundStyle(.secondary).monospacedDigit()
                }
                if let stop {
                    Button {
                        stopping=true
                        stop.request()
                    } label: {Label(stopping ? "Stopping and verifying…":"Stop and Save",systemImage:"stop.fill")}
                        .disabled(stopping).buttonStyle(.borderedProminent).tint(.orange)
                }
            }
            if let f=frame {
                let total=f.target
                let received=(stop==nil && f.card=="B" ? total:0)+f.index+1
                ProgressView(value:Double(received),total:Double(stop==nil ? total*2:total)).tint(.cyan)
                VStack(spacing:0) {
                    ForEach(traces.indices,id:\.self) { i in
                        CodePlot(trace:traces[i],tint:traceColor(ScopeSettings.names[i]),visible:traces[i].data.indices)
                        if i<3 {Divider()}
                    }
                }.background(Color(white:0.052)).clipShape(RoundedRectangle(cornerRadius:7))
                let first=f.index*PXIeStreamBlockBytes/8
                HStack {
                    Text("Groups \(first)–\(first+PXIeStreamBlockBytes/8-1)")
                    Spacer()
                    Text(f.index+1==total ? "Verifying complete recording…" : "Divisor \(String(f.divisor))  ·  Raw ADC codes")
                }.font(.callout).monospacedDigit()
            } else {
                ProgressView("Waiting for the first verified window…").frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            Text(stop==nil ? "Preview shows the latest window. All windows, overlaps and the driver cache will be verified when capture finishes." : "Preview shows the latest window. All acknowledged windows are written to disk. File and hardware state are verified after stop.")
                .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,maxHeight:.infinity).task {
            while !Task.isCancelled {
                if let value=mailbox.latest(),frame?.card != value.card || frame?.index != value.index {
                    let raw=value.columns()
                    guard raw.count==4 else {return}
                    traces=raw.enumerated().map { i,values in
                        let bias=RingReport.hasTwoInputs(value.divisor) ? "  ·  Offset \(i%2)":""
                        return CodeTrace(name:"\(value.card)  ·  4n"+(i>0 ? "+\(i)":"")+bias,data:values)
                    }
                    frame=value
                }
                do {try await Task.sleep(nanoseconds:33_333_333)} catch {return}
            }
        }
    }
}

/// Always use the same vertical scale for both cards on a row.
private struct PairReadings:View {
    let traces:[CodeTrace]
    let index:Int?
    var body:some View {
        Grid(alignment:.leading,horizontalSpacing:14,verticalSpacing:6) {
            GridRow {
                Text("Word Position")
                Text("A Mean").foregroundStyle(.cyan)
                Text("B Mean").foregroundStyle(.yellow)
                Text("A Range").foregroundStyle(.cyan)
                Text("B Range").foregroundStyle(.yellow)
                Text("A Cursors").foregroundStyle(.cyan)
                Text("B Cursors").foregroundStyle(.yellow)
            }
            Divider()
            ForEach(0..<4,id:\.self) { i in
                let a=traces[i], b=traces[i+4]
                GridRow {
                    Text(a.name).bold()
                    Text(String(format:"%.2f",a.mean))
                    Text(String(format:"%.2f",b.mean))
                    Text("\(a.low)…\(a.high)")
                    Text("\(b.low)…\(b.high)")
                    Text(index.map{String(a.data[$0])} ?? "—")
                    Text(index.map{String(b.data[$0])} ?? "—")
                }
            }
        }.font(.system(.callout,design:.monospaced))
        .help("ADC code statistics cover all 2048 groups in this segment. Cursors align to each board's estimated reference.")
    }
}

private struct CodePlot: View {
    let trace: CodeTrace
    let tint: Color
    let visible: Range<Int>
    var other: CodeTrace?=nil
    var body: some View {
        Canvas { context,size in
            guard !visible.isEmpty else { return }
            let low=min(trace.low,other?.low ?? trace.low), high=max(trace.high,other?.high ?? trace.high)
            let mid=Double(low+high)/2
            let amplitude=Double(max(2,high-low))
            var grid=Path()
            for i in 1...9 {
                let x=size.width*CGFloat(i)/10
                grid.move(to:CGPoint(x:x,y:0))
                grid.addLine(to:CGPoint(x:x,y:size.height))
            }
            grid.move(to:CGPoint(x:0,y:size.height/2))
            grid.addLine(to:CGPoint(x:size.width,y:size.height/2))
            context.stroke(grid,with:.color(.white.opacity(0.14)),lineWidth:0.8)
            func path(_ trace: CodeTrace) -> Path {
                let indexes=trace.displayIndices(visible,columns:max(1,Int(size.width)))
                var path=Path()
                for (i,k) in indexes.enumerated() {
                    let x=size.width*CGFloat(k-visible.lowerBound)/CGFloat(max(1,visible.count-1))
                    let y=size.height*(0.5-0.78*(Double(trace.data[k])-mid)/amplitude)
                    if i==0 { path.move(to:CGPoint(x:x,y:y)) }
                    else { path.addLine(to:CGPoint(x:x,y:y)) }
                    if indexes.count==1 { path.addLine(to:CGPoint(x:size.width,y:y)) }
                }
                return path
            }
            if let other {
                // Equal weights. Screen blending preserves both colours
                // and makes coincident excursions brighter in dense views.
                let alpha:Double=visible.count>Int(size.width)*3 ? 0.56 : 0.90
                context.blendMode = .screen
                context.stroke(path(trace),with:.color(tint.opacity(alpha)),lineWidth:1.1)
                context.stroke(path(other),with:.color(.yellow.opacity(alpha)),lineWidth:1.1)
            } else {
                context.stroke(path(trace),with:.color(tint),lineWidth:1.2)
            }
        }
        .overlay(alignment:.topLeading) {
            Text(trace.name).font(.system(.caption,design:.monospaced).bold())
                .foregroundStyle(other==nil ? tint : .white).padding(3).background(.black.opacity(0.65)).padding(3)
        }
        .accessibilityLabel(other.map { "\(trace.name), board A \(trace.low) to \(trace.high), board B \($0.low) to \($0.high)" } ?? "\(trace.name), minimum \(trace.low), maximum \(trace.high)")
        .help(other==nil ? "Each row scales independently using the smallest and largest codes on this page" : "Cyan is board A, yellow is board B and overlaps appear brighter. Each row scales to both boards' codes")
    }
}

private struct CodeReadings: View {
    let traces: [CodeTrace]
    let isDMA: Bool
    var body: some View {
        Grid(alignment:.leading,horizontalSpacing:14,verticalSpacing:7) {
            GridRow {
                ForEach([isDMA ? "Word Index" : "Channel","Samples","Min","Max","Mean","Standard Deviation"],id:\.self) { label in
                    Text(label).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth:label == "Word Index" || label == "Channel" ? 120 : .infinity,alignment:.leading)
                }
            }
            Divider()
            ForEach(traces.indices,id:\.self) { i in
                let t=traces[i]
                GridRow {
                    Text(t.name).bold().foregroundStyle(traceColor(isDMA ? ScopeSettings.names[i%4] : t.name))
                        .frame(minWidth:isDMA ? 120 : 60,alignment:.leading)
                    Text("\(t.data.count)")
                    Text(String(t.low))
                    Text(String(t.high))
                    Text(String(format:"%.3f",t.mean))
                    Text(String(format:"%.3f",t.sd))
                }.lineLimit(1)
            }
        }.font(.system(.body,design:.monospaced)).help("Statistics include all raw codes on the current page")
    }
}

// X1 and X2 select samples, never plot pixels. Order matters for both deltas.
private struct RawCursorOverlay:View {
    let marks:RawMarkers
    let visible:Range<Int>
    let move:(RawMarkers.Handle,Int)->Void
    @State private var dragging:RawMarkers.Handle?

    var body:some View {
        GeometryReader { proxy in
            let w=proxy.size.width, h=proxy.size.height
            let dx=w/CGFloat(max(1,visible.count-1))
            let x1=dx*CGFloat(marks.first-visible.lowerBound)
            let x2=dx*CGFloat(marks.second-visible.lowerBound)
            ZStack(alignment:.topLeading) {
                Rectangle().fill(Color.white.opacity(0.059))
                    .frame(width:abs(x1-x2),height:h)
                    .offset(x:min(x1,x2))
                ForEach(0..<2,id:\.self) { i in
                    let x=i==0 ? x1:x2
                    let color:Color=i==0 ? .mint:.pink
                    Path { path in
                        path.move(to:CGPoint(x:x,y:0))
                        path.addLine(to:CGPoint(x:x,y:h))
                    }.stroke(color,lineWidth:1.5)
                    Text(i==0 ? "X1":"X2")
                        .font(.system(.caption,design:.monospaced).bold())
                        .foregroundStyle(.black)
                        .padding(.horizontal,5).padding(.vertical,2)
                        .background(color,in:RoundedRectangle(cornerRadius:4))
                        .position(x:max(14,min(w-14,x)),y:i==0 ? 12:max(12,h-12))
                }
            }
            .frame(width:w,height:h).contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged { event in
                guard let index=RawMarkers.index(Double(event.location.x),width:Double(w),in:visible) else {return}
                let which=dragging ?? marks.nearest(index)
                dragging=which
                move(which,index)
            }.onEnded { _ in dragging=nil })
        }
        .accessibilityLabel("Drag the nearest cursor or use the step buttons below to move one sample at a time")
    }
}

private struct RawCursorBar:View {
    let marks:RawMarkers
    let visible:Range<Int>
    let paired:Bool
    @Binding var card:Int
    let position:(Int)->String
    let move:(RawMarkers.Handle,Int)->Void

    private func step(_ label:String,_ which:RawMarkers.Handle,_ index:Int,_ color:Color) -> some View {
        HStack(spacing:4) {
            Text(label).foregroundStyle(color).bold()
            Text(position(index)).monospacedDigit()
            Stepper(label,value:Binding(get:{index},set:{move(which,$0)}),in:visible.lowerBound...(visible.upperBound-1))
                .labelsHidden().controlSize(.small)
                .accessibilityValue(position(index))
        }
    }
    var body: some View {
        HStack(spacing:10) {
            step("X1",.first,marks.first,.mint)
            step("X2",.second,marks.second,.pink)
            Spacer(minLength:0)
            Text("Δn \(String(marks.distance))").bold()
            Text("\(String(marks.interval.count)) samples").foregroundStyle(.secondary)
            if paired {
                Picker("Measurement Board",selection:$card) {
                    Text("A").tag(0)
                    Text("B").tag(1)
                }.labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
            }
        }
        .font(.system(.caption,design:.monospaced)).lineLimit(1)
        .help(paired ? "Positions use groups relative to reference. Board sample phases are uncalibrated. Δn = X2 − X1" :
                       "Drag a cursor or use the step buttons. Δn = X2 − X1. Statistics include both endpoints")
    }
}

private struct RawCursorReadings:View {
    let traces:[CodeTrace]
    let marks:RawMarkers
    let dma:Bool
    let paired:Bool
    let card:Int
    var body:some View {
        Grid(alignment:.leading,horizontalSpacing:10,verticalSpacing:6) {
            GridRow {
                Text(paired ? (card==0 ? "Board A · Word Position":"Board B · Word Position") : dma ? "Word Index":"Channel")
                Text("X1").foregroundStyle(.mint)
                Text("X2").foregroundStyle(.pink)
                Text("Code Difference").help("X2 code minus X1 code")
                Text("Peak-to-Peak")
                Text("Mean")
                Text("RMS").help("Root mean square of all selected codes, including DC")
            }.font(.caption).foregroundStyle(.secondary)
            Divider()
            let base=paired && card==1 ? 4:0
            ForEach(base..<min(traces.count,base+4),id:\.self) { i in
                let trace=traces[i]
                if let m=trace.reading(marks) {
                    GridRow {
                        Text(trace.name).bold()
                            .foregroundStyle(paired ? (card==0 ? Color.cyan:Color.yellow) :
                                     traceColor(dma ? ScopeSettings.names[i%4]:trace.name))
                        Text(String(m.first))
                        Text(String(m.second))
                        Text(String(m.delta))
                        Text(String(m.peakToPeak))
                        Text(String(format:"%.2f",m.mean))
                        Text(String(format:"%.2f",m.rms))
                    }.lineLimit(1)
                }
            }
        }
        .font(.system(.body,design:.monospaced))
        .frame(maxWidth:.infinity)
        .help("Raw-code statistics include X1 and X2. Horizontal distance is in groups or samples.")
    }
}
