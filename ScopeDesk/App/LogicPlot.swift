import SwiftUI

/// Draw the digitized input levels before protocol-specific polarity changes.
/// An edge belongs to the first sample at its new level. Group subpixel edges
/// without losing the fact that both levels occurred inside the pixel.
private extension LogicSignal {
    func firstEdge(atOrAfter sample: Int) -> Int {
        var lo = 0, hi = edges.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if edges[mid] < sample { lo = mid + 1 } else { hi = mid }
        }
        return lo
    }

    func steps(_ range: Range<Int>, in rect: CGRect) -> Path {
        let width = rect.width / CGFloat(range.count)
        let top = rect.minY, bottom = rect.maxY
        func y(_ sample: Int) -> CGFloat { self[sample] ? top : bottom }
        var path = Path()
        path.move(to: CGPoint(x: rect.minX, y: y(range.lowerBound)))
        var k = firstEdge(atOrAfter: range.lowerBound + 1)
        while k < edges.count, edges[k] < range.upperBound {
            let edge = edges[k]
            let start = width * Double(edge - range.lowerBound)
            let x = rect.minX + start
            path.addLine(to: CGPoint(x: x, y: y(edge - 1)))
            path.addLine(to: CGPoint(x: x, y: y(edge)))
            k += 1
            if width < 1, k < edges.count {
                let stop = min(range.upperBound, range.lowerBound + Int(ceil((floor(start) + 1) / width)))
                if edges[k] < stop {
                    k = firstEdge(atOrAfter: stop)
                    path.addLine(to: CGPoint(x: x, y: y(stop - 1)))
                }
            }
        }
        path.addLine(to: CGPoint(x: rect.maxX, y: y(range.upperBound - 1)))
        return path
    }
}

struct LogicPlot: View {
    @ObservedObject var desk: DeskModel
    @State private var hover: Double?
    @State private var origin: ScopeViewport?
    #if os(iOS)
    @GestureState private var pinching=false
    @State private var originalZoom:ScopeViewport?
    #else
    @State private var magnification = 1.0
    #endif

    var body: some View {
        VStack(spacing: 0) {
            if let error = desk.analysisError {
                Spacer()
                Label(error, systemImage: "info.circle")
                    .foregroundStyle(DeskColor.muted).padding().multilineTextAlignment(.center)
                Spacer()
            } else if let data = desk.current?.logic {
                chart(data, view: desk.busView)
                readout(data)
                Overview(desk: desk, lanes: Lane.make(desk))
                    .frame(height: 29).padding(.horizontal, 15).padding(.bottom, 11)
            } else {
                Spacer()
                ProgressView().controlSize(.small)
                Spacer()
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func chart(_ data: LogicAnalysis, view: ScopeViewport) -> some View {
        GeometryReader { geometry in
            let g = PlotGeometry(geometry.size)
            Canvas { context, _ in
                draw(&context, grid: g, data: data, view: view)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                if case .active(let p) = phase, g.rect.contains(p) { hover = g.fraction(p) } else { hover = nil }
            }
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                #if os(iOS)
                guard !pinching else {return}
                #endif
                let original = origin ?? view
                origin = original
                let delta = Int((value.translation.width / g.width * Double(original.range.count)).rounded())
                desk.busView.set(first: original.range.lowerBound - delta, count: original.range.count)
            }.onEnded { value in
                defer { origin = nil }
                #if os(iOS)
                guard origin != nil,!pinching else {return}
                #endif
                guard abs(value.translation.width) < 4 else { return }
                let i = view.index(at: g.fraction(value.location))
                let pixels = g.width / Double(view.range.count)
                let match = data.report.events.enumerated().first { _, event in
                    let distance = max(0, max(event.first - i, i - event.first - event.count + 1))
                    return Double(distance) * pixels < 2
                }
                if let match { desk.focusLogicEvent(data.report.offset + match.offset) }
            })
            #if os(iOS)
            .simultaneousGesture(MagnifyGesture()
                .updating($pinching) { _, active, _ in active=true }
                .onChanged { gesture in
                    origin=nil
                    var next=originalZoom ?? view
                    if originalZoom==nil {originalZoom=next}
                    next.magnify(gesture.magnification,anchor:g.fraction(gesture.startLocation))
                    desk.busView=next
                }.onEnded { _ in originalZoom=nil })
            .simultaneousGesture(SpatialTapGesture(count:2).onEnded { tap in
                desk.busView.magnify(2,anchor:g.fraction(tap.location))
            })
            #else
            .simultaneousGesture(MagnificationGesture().onChanged { scale in
                desk.busView.magnify(scale / magnification, anchor: hover ?? 0.5)
                magnification = scale
            }.onEnded { _ in magnification = 1 })
            #endif
            .accessibilityLabel(L("Digital waveform, {0}, {1} visible samples", desk.logic.bus.title, view.range.count))
        }
    }

    private func draw(_ context: inout GraphicsContext, grid g: PlotGeometry, data: LogicAnalysis, view: ScopeViewport) {
        let input = data.input, report = data.report, setup = report.options
        let start = view.range.lowerBound - input.range.lowerBound
        guard start >= 0, start + view.range.count <= input.range.count else { return }
        let range = start..<(start + view.range.count)
        let tick = g.width / CGFloat(view.range.count)
        func x(_ index: Int) -> CGFloat { g.left + CGFloat(index - view.range.lowerBound) * tick }
        g.grid(&context, rows: 1)
        let pair = setup.bus.bipolar && setup.secondary == nil ? input.poles[setup.data] : nil
        let names = pair == nil ? setup.names : [setup.data, setup.data]
        let bandHeight: CGFloat = 39
        let step = max(1, g.height - bandHeight) / CGFloat(names.count)
        let bandTop = g.top + 6
        g.label("BUS", g.left - 8, bandTop + 12, &context, anchor: .trailing, color: DeskColor.accent,
                size: 10.5, weight: .semibold)
        for (number, item) in report.events.enumerated() {
            let left = max(g.left, x(item.first)), right = min(g.x(1), x(item.first + item.count))
            guard right > left else { continue }
            let selected = desk.selectedLogicIndex == report.offset + number
            let color = !item.errors.isEmpty ? DeskColor.amber : selected ? DeskColor.blue : DeskColor.accent
            if selected {
                let mask = CGRect(x: left, y: g.top, width: max(1, right - left), height: g.height)
                context.fill(Path(mask), with: .color(color.opacity(0.09)))
                g.rule(left, color: color.opacity(0.72), &context, dashed: true)
                g.rule(right, color: color.opacity(0.72), &context, dashed: true)
            }
            let rect = CGRect(x: left, y: bandTop, width: max(1, right - left - 1.5), height: 24)
            let box = Path(roundedRect: rect, cornerRadius: min(4, rect.width / 3))
            context.fill(box, with: .color(color.opacity(selected ? 0.38 : 0.17)))
            context.stroke(box, with: .color(color.opacity(selected ? 0.97 : 0.54)), lineWidth: 0.9)
            let capacity = Int((rect.width - 6) / 6.6)
            if capacity >= 2 {
                var label = item.displayValue
                if label.hasPrefix("0x"), label.count == 4, capacity < 4 { label.removeFirst(2) }
                if label.count > capacity { label = String(label.prefix(capacity - 1)) + "…" }
                g.label(label, rect.midX, rect.midY, &context, color: color, size: 10.5, weight: .medium)
            }
        }
        if report.total == 0 {
            g.label(L("No decodable events with these settings"), g.left + 10, bandTop + 12, &context, anchor: .leading)
        }
        for (i, name) in names.enumerated() {
            let derived = pair.map { i == 0 ? $0.positive : $0.negative }
            guard let signal = derived ?? input.signals[name] else { continue }
            let role = pair != nil ? ((i == 0) != setup.inverted ? "+" : "−") : setup.bus.pin(name, setup)
            let color = pair != nil && i == 1 ? DeskColor.blue : DeskColor.trace(name)
            let y = g.top + bandHeight + step * CGFloat(i)
            let height = min(92, step * 0.53)
            let line = CGRect(x: g.left, y: y + (step - height) / 2, width: g.width, height: height)
            g.label(name, g.left - 8, line.midY - 7, &context, anchor: .trailing, color: color, size: 11, weight: .semibold)
            g.label(role, g.left - 8, line.midY + 7, &context, anchor: .trailing,
                    color: DeskColor.muted, size: 9)
            for rail in [line.minY, line.maxY] {
                var guide = Path()
                guide.move(to: CGPoint(x: line.minX, y: rail))
                guide.addLine(to: CGPoint(x: line.maxX, y: rail))
                context.stroke(guide, with: .color(color.opacity(0.15)), style: StrokeStyle(lineWidth: 1, dash: [2, 4]))
            }
            let trace = signal.steps(range, in: line)
            context.stroke(trace, with: .color(color.opacity(0.09)), lineWidth: 3.5)
            context.stroke(trace, with: .color(color), lineWidth: 1.35)
        }
        let ticks = min(5, view.range.count - 1)
        for i in 0...ticks {
            let index = view.index(at: Double(i) / Double(max(1, ticks)))
            g.label(desk.xValue(index), x(index), g.y(1) + 14, &context,
                    anchor: i == 0 ? .leading : i == ticks ? .trailing : .center)
        }
        if let hover { g.rule(g.x(hover), color: DeskColor.ink.opacity(0.6), &context, dashed: true) }
    }

    private func readout(_ data: LogicAnalysis) -> some View {
        let report = data.report
        return HStack(spacing: 16) {
            if let hover {
                let index = desk.busView.index(at: hover)
                Text(desk.xValue(index))
                ForEach(report.options.names, id: \.self) { name in
                    let i = index - data.input.range.lowerBound
                    if report.options.bus.bipolar, report.options.secondary == nil,
                       let pair = data.input.poles[name], pair.positive.bits.indices.contains(i) {
                        let state = pair.positive[i] ? "+1" : pair.negative[i] ? "−1" : "0"
                        Text(name + "  " + state).foregroundStyle(DeskColor.trace(name))
                    } else if let line = data.input.signals[name], line.bits.indices.contains(i) {
                        Text(name + (line[i] ? "  1" : "  0")).foregroundStyle(DeskColor.trace(name))
                    }
                }
            } else {
                Text(sampleCountText(desk.busView.range.count)).foregroundStyle(DeskColor.muted)
                Text("Fs " + compact(data.input.rateHz, "S/s"))
                if let baud = report.baud {
                    Text(L("Rate ") + compact(baud, "bit/s", digits: 6)).foregroundStyle(DeskColor.accent)
                }
                if let fast = report.dataBaud, fast != report.baud {
                    Text(L("Data ") + compact(fast, "bit/s", digits: 6)).foregroundStyle(DeskColor.blue)
                }
            }
            Spacer(minLength: 0)
            if report.options.bus == .arinc429 {
                Text(L("Odd parity cannot verify polarity")).foregroundStyle(DeskColor.amber)
            }
            Text(L("Score {0}%", Int((report.confidence * 100).rounded()))).foregroundStyle(DeskColor.muted)
        }.font(mono(11)).lineLimit(1).minimumScaleFactor(0.75).padding(.horizontal, 16).frame(height: 30)
    }
}
