import Foundation

extension DeskModel {
    /// Holding the display also pins the exact selection used by manual export.
    /// The capture loop and live MCP snapshot still follow incoming pages.
    struct MeterHold {
        let selection: DeskSelection
        let analysis: DeskPage.Analysis
        let log: MeterLog
        let serial: Int
    }

    struct MeterLog {
        private struct Identity: Equatable {
            let channel, source, unit: String
            let provenance: [String?]
            let dt: Double?
            let range: Range<Int>
            let dmm: DMMSettings?
            let counter: CounterSettings?
        }

        struct Point {
            let serial: Int
            let value: Double?
            let alert: Bool
        }

        private var lastPage: UUID?
        private var identity: Identity?
        private(set) var points = [Point]()
        private(set) var moments = MeterMoments()
        private(set) var frames = 0
        private(set) var alerts = 0

        mutating func append(_ data: DeskPage.Analysis, frame: ScopeFrame, serial: Int) {
            let k = data.key
            let tags = ["card", "registryID", "source", "encoding", "layout", "dmaRecord", "slotOffsetBytes",
                        "operation", "acquisition", "bus", k.channel].map { frame.metadata.details[$0] }
            let id = Identity(channel: k.channel, source: frame.source, unit: frame.unit,
                              provenance: tags, dt: frame.intervalS, range: k.range, dmm: k.dmm, counter: k.counter)
            if identity != id { self = .init(); identity = id }
            guard lastPage != k.id else { return }
            lastPage = k.id
            guard let status = data.dmm?.series.latest?.status ?? data.counter?.series.latest?.status else { return }
            let value = data.dmm?.series.latest?.value ?? data.counter?.series.latest?.value
            if let value { moments.add(value) }
            frames += 1
            if status != .ok { alerts += 1 }
            if points.count == 256 { points.removeFirst() }
            points.append(.init(serial: serial, value: value, alert: status != .ok))
        }
    }

    var displayedMeter: DeskPage.Analysis? { heldMeter?.analysis ?? current }
    var displayedLog: MeterLog { heldMeter?.log ?? meterLog }

    func holdReading() {
        if heldMeter != nil { heldMeter = nil; return }
        guard plot.meter, let current, current.dmm?.series.latest != nil || current.counter?.series.latest != nil else { return }
        heldMeter = .init(selection: selection, analysis: current, log: meterLog, serial: serial)
    }

    func resetMeterLog() {
        meterLog = .init()
        if let current, plot.meter {
            meterLog.append(current, frame: page.sourceFrame(primary), serial: serial)
        }
    }

    func zeroMeter() {
        guard plot == .dmm, heldMeter == nil else { return }
        if dmm.relative == nil { dmm.relative = current?.dmm?.series.latest?.absolute }
        else { dmm.relative = nil }
    }

    func prepareMeters(previous: DeskPage) {
        let changed = previous.unit(primary) != page.unit(primary)
        if changed || (page.unit(primary) != "V" && dmm.mode.needsVolts) {
            dmm = DMMSettings(gate: dmm.gate)
            counter.threshold = nil; counter.hysteresis = nil
            counter.otherThreshold = nil; counter.otherHysteresis = nil
        }
        if frame.intervalS == nil {
            if dmm.gate.seconds != nil { dmm.gate = .init() }
            if counter.gate.seconds != nil { counter.gate = .init() }
            if counter.mode.needsClock { counter = .init(gate: counter.gate) }
            if counter.nominalHz != nil { counter.nominalHz = nil; counter.tolerancePPM = nil }
        }
        if counter.mode.paired, !channels.contains(counter.other ?? "") || counter.other == primary {
            if let name = channels.first(where: { $0 != primary }) { counter.other = name }
            else { counter = .init(gate: counter.gate) }
        }
        if previous.frame.source != frame.source || previous.frame.intervalS != frame.intervalS ||
           previous.channels != channels { heldMeter = nil }
    }

    func setDMMMode(_ mode: DMMMode) {
        guard mode != dmm.mode else { return }
        // Never assume a shunt, load or excitation. Wait for an explicit
        // parameter before showing a computed electrical value.
        var options = DMMSettings(mode: mode, gate: dmm.gate)
        if mode.current { options.shuntOhms = dmm.shuntOhms }
        if mode.excitation { options.testCurrentA = dmm.testCurrentA }
        if mode.resistive { options.leadOhms = dmm.leadOhms }
        dmm = options
    }

    func setCounterMode(_ mode: CounterMode) {
        var updates = counter
        updates.mode = mode
        if !mode.usesRate { updates.method = .reciprocal }
        if mode != .frequency && mode != .deviation { updates.nominalHz = nil; updates.tolerancePPM = nil }
        if mode != .rpm { updates.pulsesPerRevolution = nil }
        if mode.paired {
            if updates.other == nil { updates.other = channels.first { $0 != primary } }
        } else {
            updates.other = nil
            updates.otherThreshold = nil
            updates.otherHysteresis = nil
            updates.otherFalling = false
        }
        counter = updates
    }

    func showMeterDemo(_ view: DeskPlot) {
        guard view.meter, !locked else { return }
        var setup = DeskRequest()
        if view == .dmm {
            setup.simulation.rateHz = 200_000
            setup.simulation.samples = 24_000
            setup.simulation.channels = [
                "A0": .init(frequencyHz: 1000, amplitudeV: 0.2, offsetV: 3.3, noiseV: 0.01),
                "A1": .init(frequencyHz: 2000, amplitudeV: 0.002, offsetV: 0.012)
            ]
            dmm = DMMSettings(gate: .init(samples: 200))
        } else {
            setup.simulation.samples = 100_001
            setup.simulation.channels = [
                "A0": .init(shape: .sweep, frequencyHz: 9800, amplitudeV: 1.5, offsetV: 1.5,
                            endHz: 10200, sweepS: 0.025),
                "A1": .init(frequencyHz: 4000, amplitudeV: 1.0, offsetV: 1.0)
            ]
            counter = CounterSettings(gate: .init(samples: 1000), nominalHz: 10000, tolerancePPM: 15000)
        }
        signalPage = nil; signalReturn = nil
        heldMeter = nil; meterLog = .init(); showMeterHistory = false
        loadExample(setup, view: view, panel: 2)
    }
}
