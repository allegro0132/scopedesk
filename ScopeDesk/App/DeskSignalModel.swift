import Foundation

enum IntegrityView: String, CaseIterable {
    case eye = "Eye"
    case edges = "Edge overlay"
    case timing = "TIE trend"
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
        let precise = cycle.periodS.map { String(format: "%.8g s", $0) } ?? String(format: L("%.8g samples"), cycle.periodSamples)
        status = L("PWM #{0} · interpolated period {1} · nearest samples marked", cycle.index + 1, precise)
    }

    func showTimingInTime(_ item: TimingEvent) {
        guard plot == .integrity, !locked else { return }
        showSignalInTime(item.first, item.count)
        guard plot == .time else { return }
        let direction = item.rising ? L("Rising edge") : L("Falling edge")
        let delta = String(format: "%+.6g UI", item.tieUI)
        status = L("{0} #{1} · TIE {2} · samples bracketing the crossing marked", direction, item.index + 1, delta)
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
        status = L("{0} · {1} · source samples {2}…{3}", plot.label, primary, frame.first + first, frame.first + b)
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
        status = L("Restored the {0} analysis gate", plot.label)
    }
}
