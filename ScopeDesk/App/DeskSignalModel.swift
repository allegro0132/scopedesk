import Foundation

enum IntegrityView: String, CaseIterable {
    case eye = "眼图"
    case edges = "边沿叠加"
    case timing = "TIE 趋势"
}

extension DeskModel {
    struct SignalPage {
        let id: UUID
        let plot: DeskPlot
        let channel: String
        let range: Range<Int>
        let offset: Int
    }

    struct SignalReturn {
        let id: UUID
        let plot: DeskPlot
        let channel: String
        let gate: DeskGate
        let viewport: ScopeViewport
        let cursors: Bool
        let a, b: Int
        let page: SignalPage?
    }

    var signalOffset: Int {
        guard let position = signalPage, position.id == page.id, position.plot == plot,
              position.channel == primary, position.range == gateRange else { return 0 }
        return position.offset
    }

    func turnSignalPage(_ offset: Int) {
        let total = current?.pwm?.matches ?? current?.integrity?.eye?.maskEvents ?? current?.dmm?.series.plan.total
            ?? current?.counter?.series.plan.total ?? 0
        guard plot.signal || plot.meter, heldMeter == nil, (0..<total).contains(offset) else { return }
        signalPage = SignalPage(id: page.id, plot: plot, channel: primary, range: gateRange, offset: offset)
    }

    func showSignalDemo(_ view: DeskPlot) {
        guard view.signal, !locked else { return }
        var setup = DeskRequest()
        let shape: ScopeSimulation.Shape = view == .pwm ? .pwm : .nrz
        setup.simulation.channels = ["A0": ScopeSimulation.signalPreset(shape, rateHz: setup.simulation.rateHz)]
        signalPage = nil
        signalReturn = nil
        integrityView = .eye
        showMaskEvents = false
        if view == .pwm { pwm = .init() } else { integrity = .init() }
        loadExample(setup, view: view, panel: 2)
    }

    /// The raw slice includes samples bracketing both crossings. Point
    /// the cursors at the nearest samples instead of inflating the period
    /// by including the extra bracket in the cursor-to-cursor interval.
    func showCycleInTime(_ cycle: PWMCycle) {
        guard plot == .pwm, !locked else { return }
        showSignalInTime(cycle.first, cycle.count)
        guard plot == .time else { return }
        a = Int(cycle.crossingSample.rounded())
        b = Int((cycle.crossingSample + cycle.periodSamples).rounded())
        let precise = cycle.periodS.map { String(format: "%.8g s", $0) } ?? String(format: "%.8g 点", cycle.periodSamples)
        status = "PWM #\(cycle.index + 1) · 插值周期 \(precise) · 游标取最近样点"
    }

    func showTimingInTime(_ item: TimingEvent) {
        guard plot == .integrity, !locked else { return }
        showSignalInTime(item.first, item.count)
        guard plot == .time else { return }
        let direction = item.rising ? "上升沿" : "下降沿"
        let delta = String(format: "%+.6g UI", item.tieUI)
        status = "\(direction) #\(item.index + 1) · TIE \(delta) · 游标标出交越两侧样点"
    }

    /// Inspect with the time cursors without losing the measurement gate
    /// or the table page that produced the selected result.
    func showSignalInTime(_ first: Int, _ count: Int) {
        guard !locked, plot.signal || plot.meter || plot.radio, heldMeter == nil, count > 0, first >= gateRange.lowerBound,
              first <= gateRange.upperBound - count else { return }
        signalReturn = SignalReturn(id: page.id, plot: plot, channel: primary, gate: gate,
                                    viewport: viewport, cursors: cursors, a: a, b: b, page: signalPage)
        let span = min(recordRange.count, max(64, count * 3))
        viewport = ScopeViewport(recordRange)
        viewport.set(first: first + (count - span) / 2, count: span)
        hidden.remove(primary)
        if plot == .iq || plot == .vsa || (plot == .rf && radio.complex) { hidden.remove(secondary) }
        a = first
        b = first + count - 1
        cursors = true
        gate = .record
        status = "\(plot.rawValue) · \(primary) · 源点号 \(frame.first + first)…\(frame.first + b)"
        plot = .time
        inspector = 2
    }

    func restoreSignalView() {
        guard let state = signalReturn, state.id == page.id, state.channel == primary,
              state.viewport.bounds == recordRange else { return }
        viewport = state.viewport
        signalPage = state.page
        gate = state.gate
        a = state.a; b = state.b
        cursors = state.cursors
        plot = state.plot
        inspector = 2
        signalReturn = nil
        status = "已恢复\(plot.rawValue)分析选区"
    }
}
