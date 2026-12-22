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
                    Picker("卡与段",selection:Binding(get:{ data.label },set:{ model.select(data,id:$0) })) {
                        ForEach(data.available,id:\.self) { id in Text(id).tag(id) }
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    .help("选择卡与段号，切换时校验报告和原始文件")
                    Text(data.pattern ? "ADC 内部图样" : "ADC 正常模式")
                        .foregroundStyle(data.pattern ? Color.orange : Color.cyan)
                    if let bias=data.biasChannel { Text("偏置 \(bias) +512") }
                    Spacer()
                    if let d=data.sharedIntervalDelta {
                        Button("双卡对照") { model.compare(data,record:data.record) }
                            .help("把 A 和 B 同一段放在相同的码值坐标内，以各自的参考位置为零")
                        Text("间隔差 \(d) 计数").foregroundStyle(.cyan)
                            .help("B 参考间隔减 A 参考间隔。两次触发的间隔一致不代表采样相位相同。")
                    }
                    if let position=data.position {
                        Text("÷\(String(position.divisor)) · \(position.groups) 组 · \(position.hasTDC ? "含 TDC" : "粗计时")")
                            .help("按 NI 时间戳估计裁切，参考位置 n = \(position.referenceGroup)，尚未标定")
                    } else if let blocks=data.streamBlockCount {
                        Text("\(blocks) 窗 · \(data.values.count/4) 组 · ÷1250")
                            .help("一次武装，已按原始数据核对各 256 字节重叠区。最后一窗后停止，双卡独立。")
                    } else if let positions=data.activeProgress {
                        Text("采集中 · 2048 组 · ÷250")
                            .help("同一次武装，三个写入位置为 " + positions.map(String.init).joined(separator:" → ") + " 字节。尚未验证连续流。")
                    } else {
                        Text("\(data.values.count) 字 · 10 位有符号")
                    }
                    Image(systemName:"checkmark.shield").foregroundStyle(.green).help("已核对 SHA-256")
                }
            case .paired(let pair):
                HStack(spacing:12) {
                    Picker("同段对照",selection:Binding(get:{ pair.a.record },set:{ model.compare(pair.a,record:$0) })) {
                        Text("第 1 段").tag(1)
                        Text("第 2 段").tag(2)
                    }
                    .labelsHidden().pickerStyle(.segmented).fixedSize()
                    Button("只看 A") { model.select(pair.a,id:pair.a.label) }
                    Button("只看 B") { model.select(pair.b,id:pair.b.label) }
                    Spacer()
                    Label("A",systemImage:"line.diagonal").foregroundStyle(.cyan)
                    Label("B",systemImage:"line.diagonal").foregroundStyle(.yellow)
                    Text("÷\(String(pair.divisor)) · 间隔差 \(pair.delta) 计数")
                        .help("按两卡各自的参考位置对照，未标定采样相位。两条线使用相同的码值范围。")
                    Image(systemName:"checkmark.shield").foregroundStyle(.green).help("已核对双卡事件和四段波形")
                }
            case .depth(let page):
                let file=page.file
                HStack(spacing:10) {
                    Button {model.select(page,number:page.number-1)} label: {Image(systemName:"chevron.left")}
                        .disabled(page.number==1).help("上一页")
                    Picker("页",selection:Binding(get:{page.number},set:{model.select(page,number:$0)})) {
                        ForEach(1...file.pages,id:\.self) { n in Text("\(n) / \(file.pages)").tag(n) }
                    }.fixedSize().labelsHidden()
                    Button {model.select(page,number:page.number+1)} label: {Image(systemName:"chevron.right")}
                        .disabled(page.number==file.pages).help("下一页")
                    Button("参考点") {model.select(page,number:file.referencePage)}
                    if let b=page.peer {
                        Button("只看 A") {model.select(file,number:page.number)}
                        Button("只看 B") {model.select(b,number:page.number)}
                        Button("导出全段") {model.exportDepthPair(page)}
                            .help("将两张卡的整个同段导出为一个 CSV，保留各自的原始组号")
                    } else {
                        Button("双卡对照") {model.compare(page)}
                            .help("从同一目录核对并打开另一卡的同段长记录")
                        Text("\(file.report.label) · \(file.report.groups) 组")
                            .help("共 688 窗。参考点前 1280000 组，后 1359936 组。未标定时基和通道。")
                    }
                    if file.report.origin=="fixture" {Text("测试数据").foregroundStyle(.orange)}
                    Spacer()
                    Image(systemName:"checkmark.shield").foregroundStyle(.green)
                        .help("已校验全部四段短窗、687 处交叠、DMA 状态和本段摘要")
                }
            case .stream(let page):
                HStack(spacing:10) {
                    let file=page.file,r=file.report
                    Button {model.select(file,number:page.number-1)} label: {Image(systemName:"chevron.left")}
                        .disabled(page.number==1).help("上一页")
                    Picker("页",selection:Binding(get:{page.number},set:{model.select(file,number:$0)})) {
                        ForEach(1...file.pages,id:\.self) {n in Text("\(n) / \(file.pages)").tag(n)}
                    }.fixedSize().labelsHidden()
                    Button {model.select(file,number:page.number+1)} label: {Image(systemName:"chevron.right")}
                        .disabled(page.number==file.pages).help("下一页")
                    Text("\(r.card) 卡 · \(r.logicalWindows) 窗 · \(r.groups) 组")
                        .help("收到 \(r.frames) 个 DMA 窗口，去除重复读取和重叠部分后共 \(r.groups) 组")
                        .help("÷\(String(r.divisor)) 分频。每页至多 32 窗，组编号保持板载顺序。")
                    if r.origin=="fixture" {Text("测试数据").foregroundStyle(.orange)}
                    if r.stoppedEarly {Text("提前停止").foregroundStyle(.orange)}
                    Spacer()
                    Button("导出全部 CSV") {model.exportStream(file)}
                    Image(systemName:"checkmark.shield").foregroundStyle(.green)
                        .help("已逐窗校验 DMA 状态、\(r.stats.matches) 处重叠、文件摘要和停机状态")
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
            model.message="记录或页号超出范围"
            return
        }
        if r != page.record || p != page.number { model.select(page,record:r,number:p) }
    }

    var body: some View {
        let header=page.summary.header
        let event=page.summary.selectedTrigger
        HStack(spacing:7) {
            Text(header.origin == .fixture ? "测试文件" : "采集文件")
                .foregroundStyle(header.origin == .fixture ? Color.orange : Color.cyan)
            if header.settings.mode == .finite {
                Text("段")
                TextField(String(page.record),text:$record)
                    .frame(width:58).onSubmit { jump(true) }.help("输入段号并按回车")
                Text("/ \(page.summary.records)")
                Stepper("选择段",value:Binding(get:{ page.record },set:{ model.select(page,record:$0,number:1) }),
                        in:1...max(1,page.summary.records)).labelsHidden()
            } else {
                Text("连续 · \(page.summary.blocks) 块")
            }
            if page.pages>1 {
                Text("页")
                TextField(String(page.number),text:$number)
                    .frame(width:58).onSubmit { jump(false) }.help("输入页号并按回车")
                Text("/ \(page.pages)")
                Stepper("选择页",value:Binding(get:{ page.number },set:{ model.select(page,record:page.record,number:$0) }),
                        in:UInt64(1)...page.pages).labelsHidden()
            }
            Spacer()
            if let skew=event?.correctedSkewTicks {
                Text("校正差 \(skew) tick").help("文件中的两卡时间戳经相位校正后的绝对差")
            }
            if let event {
                Image(systemName:"clock").help(event.ticks.keys.sorted().map {
                    "\($0)  \(event.ticks[$0]!) tick"
                }.joined(separator:"\n"))
            }
            Text(metric(header.rateHz,"S/s")).help("采集文件记录的采样率")
            Image(systemName:"checkmark.shield").foregroundStyle(.green).help("已核对 SHA-256")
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
                        Text("参考估计").font(.caption2.bold()).foregroundStyle(.orange)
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
                        Text("相对组 \(cursor-p.zero)")
                        Spacer()
                        Text("A 组 \(p.firstA+cursor)").foregroundStyle(.cyan)
                        Text("B 组 \(p.firstB+cursor)").foregroundStyle(.yellow)
                    } else {
                        Text("相对组 \(String(range.lowerBound-p.zero))")
                        Spacer()
                        Text("参考估计为 0 · 同行共用码值范围 · 采样相位未标定").foregroundStyle(.secondary)
                        Spacer()
                        Text(String(range.upperBound-p.zero-1))
                    }
                } else if let cursor, range.contains(cursor) {
                    Text((isDMA ? "n = " : "样点 ") + position(cursor))
                    ForEach(traces.indices,id:\.self) { n in
                        Spacer()
                        let label=isDMA ? "[\(4*(Int(playback.first)+cursor)+n)]" : traces[n].name
                        Text("\(label)  \(traces[n].data[cursor])").foregroundStyle(traceTint(n))
                    }
                } else {
                    Text((isDMA ? "n = " : "样点 ") + position(range.lowerBound))
                    Spacer()
                    Text(isDMA ? "按字序号分组 · 通道与时基待核实" : "移动指针查看各通道码值")
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(position(max(0,range.upperBound-1)))
                }
            }.font(.system(.caption,design:.monospaced)).lineLimit(1)
            HStack {
                Toggle("双光标",isOn:$measuring).toggleStyle(.button).disabled(range.isEmpty)
                    .help("拖动 X1、X2 或逐点调整，测量区间内的原始码")
                Label("缩放",systemImage:"magnifyingglass")
                Slider(value:$zoom,in:1...max(1.01,min(1000,Double(total)/8))).disabled(total<=8)
                Text("位置")
                Slider(value:$pan,in:0...1).disabled(range.count==total)
                if case .depth(let page)=playback, let focus=page.referenceFocus {
                    Button("放大参考点") {zoom=focus.zoom;pan=focus.pan}
                        .help("显示与原始短窗相同的 2048 组，从参考点前 1024 组开始")
                }
                Button("复位") { zoom=1;pan=0;selection=nil }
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
                Label("连续流预览",systemImage:"waveform.path").font(.headline)
                if let f=frame {
                    Text("\(f.card) 卡  ·  窗 \(f.index+1)/\(f.target)").monospacedDigit()
                    Spacer()
                    Text("板载写指针 \(f.progress) B").foregroundStyle(.secondary).monospacedDigit()
                }
                if let stop {
                    Button {
                        stopping=true
                        stop.request()
                    } label: {Label(stopping ? "停止并校验中…":"停止并保存",systemImage:"stop.fill")}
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
                    Text("组 \(first) – \(first+PXIeStreamBlockBytes/8-1)")
                    Spacer()
                    Text(f.index+1==total ? "核对完整记录…" : "分频 \(String(f.divisor))  ·  ADC 原始码")
                }.font(.callout).monospacedDigit()
            } else {
                ProgressView("等待首个校验通过的窗口…").frame(maxWidth:.infinity,maxHeight:.infinity)
            }
            Text(stop==nil ? "画面只显示最近一窗。结束后将核对全部窗口、重叠区和驱动缓存。" : "仅预览最近一窗，所有已确认窗口均写盘。停止后核验文件及硬件状态。")
                .font(.caption).foregroundStyle(.secondary)
        }.frame(maxWidth:.infinity,maxHeight:.infinity).task {
            while !Task.isCancelled {
                if let value=mailbox.latest(),frame?.card != value.card || frame?.index != value.index {
                    let raw=value.columns()
                    guard raw.count==4 else {return}
                    traces=raw.enumerated().map { i,values in
                        let bias=RingReport.hasTwoInputs(value.divisor) ? "  ·  偏置 \(i%2)":""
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
                Text("字位置")
                Text("A 均值").foregroundStyle(.cyan)
                Text("B 均值").foregroundStyle(.yellow)
                Text("A 范围").foregroundStyle(.cyan)
                Text("B 范围").foregroundStyle(.yellow)
                Text("A 光标").foregroundStyle(.cyan)
                Text("B 光标").foregroundStyle(.yellow)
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
        .help("统计当前整段 2048 组的 ADC 码值。光标只按各自的参考估计位置对齐。")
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
        .accessibilityLabel(other.map { "\(trace.name)，A 卡 \(trace.low) 到 \(trace.high)，B 卡 \($0.low) 到 \($0.high)" } ?? "\(trace.name)，最小 \(trace.low)，最大 \(trace.high)")
        .help(other==nil ? "各行独立缩放，纵向范围取自本页的最小和最大码值" : "青色 A 卡，黄色 B 卡，重合处较亮。每行按两卡的码值共同缩放")
    }
}

private struct CodeReadings: View {
    let traces: [CodeTrace]
    let isDMA: Bool
    var body: some View {
        Grid(alignment:.leading,horizontalSpacing:14,verticalSpacing:7) {
            GridRow {
                ForEach([isDMA ? "字序号" : "通道","点数","最小","最大","均值","标准差"],id:\.self) { label in
                    Text(label).font(.caption).foregroundStyle(.secondary)
                        .frame(maxWidth:label == "字序号" || label == "通道" ? 120 : .infinity,alignment:.leading)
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
        }.font(.system(.body,design:.monospaced)).help("统计范围为当前页全部原始码值")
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
        .accessibilityLabel("拖动较近的光标，或用下方的步进按钮逐点调整")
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
            Text("共 \(String(marks.interval.count)) 点").foregroundStyle(.secondary)
            if paired {
                Picker("测量卡",selection:$card) {
                    Text("A").tag(0)
                    Text("B").tag(1)
                }.labelsHidden().pickerStyle(.segmented).fixedSize().controlSize(.small)
            }
        }
        .font(.system(.caption,design:.monospaced)).lineLimit(1)
        .help(paired ? "按参考点相对组号定位，两卡采样相位尚未标定。Δn = X2 − X1" :
                       "拖动光标或用步进按钮调整。Δn = X2 − X1，统计包含两端")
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
                Text(paired ? (card==0 ? "A 卡 · 字位置":"B 卡 · 字位置") : dma ? "字序号":"通道")
                Text("X1").foregroundStyle(.mint)
                Text("X2").foregroundStyle(.pink)
                Text("码差").help("X2 码值减 X1 码值")
                Text("峰峰值")
                Text("均值")
                Text("有效值").help("选区内全部码值的均方根，包含直流分量")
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
        .help("以原始码计算，包含 X1 和 X2。横向间隔为组数或样点数。")
    }
}
