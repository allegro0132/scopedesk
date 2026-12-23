import Foundation

struct DeskDetection {
    let id: UUID
    let range: Range<Int>
    let options: LogicOptions
    let scan: LogicDetection
}

extension DeskModel {
    func setDecodeGate(_ next:DeskGate) {
        guard decodeGate != next else {return}
        resetLogicView()
        decodeGate=next
    }

    var logicOffset: Int {
        logicPageAnchor?.range == gateRange ? logicPageAnchor?.offset ?? 0 : 0
    }

    var busView: ScopeViewport {
        get {
            if let view = logicView, view.bounds == gateRange { return view }
            return ScopeViewport(gateRange)
        }
        set { logicView = newValue }
    }

    var logicReport: LogicReport? { current?.logic?.report }

    var selectedLogicEvent: LogicEvent? {
        guard let index = selectedLogicIndex, let report = logicReport else { return nil }
        let i = index - report.offset
        return report.events.indices.contains(i) ? report.events[i] : nil
    }

    var recentDetection: LogicDetection? {
        guard let detection, detection.id == page.id, detection.range == gateRange,
              logic.rateHz == detection.options.rateHz, logic.threshold == detection.options.threshold,
              logic.inverted == detection.options.inverted, logic.hysteresis == detection.options.hysteresis else { return nil }
        return detection.scan
    }

    func resetLogicView() {
        logicPageAnchor = nil
        selectedLogicIndex = nil
        logicView = nil
        detection = nil
    }

    func prepareLogic(previous: ScopeFrame, preserve: Bool) {
        if !preserve { resetLogicView() }
        if logicPageAnchor != nil { logicPageAnchor = nil }
        if selectedLogicIndex != nil { selectedLogicIndex = nil }
        if detection != nil { detection = nil }
        let rebound = previous.channels != frame.channels || previous.unit != frame.unit ||
            previous.metadata.format != frame.metadata.format
        if rebound || frame.metadata.details["bus"] != previous.metadata.details["bus"] {
            let demo = frame.metadata.format == "logicDemo" ?
                frame.metadata.details["bus"].flatMap(LogicBus.init(rawValue:)) : nil
            logic = (demo ?? logic.bus).options(channels: frame.channels, example: demo != nil,
                                                tone: frame.metadata.details["tone"] == "true")
        } else if previous.intervalS != frame.intervalS {
            logic.rateHz = nil
        }
    }

    func changeBus(_ bus: LogicBus) {
        let pins = [logic.data] + frame.channels.filter { $0 != logic.data }
        var setup = bus.options(channels: pins)
        setup.rateHz = logic.rateHz
        setup.threshold = logic.threshold
        setup.hysteresis = logic.hysteresis
        if bus.twoWire && logic.bus.twoWire {
            setup.clock = logic.clock
            setup.inverted = logic.inverted
            if [.smbus, .pmbus].contains(bus) { setup.pec = logic.pec }
        }
        if bus.audio && logic.bus.audio {
            setup.clock = logic.clock
            setup.select = logic.select
            setup.inverted = logic.inverted
            setup.wordBits = logic.wordBits
            setup.slotBits = logic.slotBits
            setup.fallingClock = logic.fallingClock
        }
        if bus.bipolar && logic.bus.bipolar {
            setup.secondary = logic.secondary
            setup.inverted = logic.inverted
        }
        if [.spi, .spiflash].contains(bus) && [.spi, .spiflash].contains(logic.bus) {
            setup.clock = logic.clock
            setup.inverted = logic.inverted
            setup.secondary = logic.secondary
            setup.select = logic.select
            setup.activeHigh = logic.activeHigh
            setup.spiMode = [0, 3].contains(logic.spiMode) ? logic.spiMode : 0
        }
        logic = setup
        logicView = nil
    }

    func showLogicDemo(_ bus: LogicBus) {
        guard !locked else { return }
        var setup = DeskRequest()
        setup.demoBus = bus
        logic = bus.options(channels: ScopeSettings.names, example: true, tone: bus == .i2s)
        decodeGate = .record
        loadExample(setup, view: .logic, panel: 0)
    }

    func showAnalogDemo() {
        loadExample(DeskRequest(), view: .time, panel: 0)
    }

    /// Keep the entire gate available for decoding and PCM extraction while
    /// opening a long capture at readable word boundaries.
    func focusAudioWords(_ report: LogicReport) {
        guard let event = report.events.first, event.count > 0 else { return }
        if let index = selectedLogicIndex, selectedLogicEvent != nil {
            focusLogicEvent(index)
            return
        }
        var view = ScopeViewport(gateRange)
        let width = min(gateRange.count, max(128, event.count * 8))
        view.set(first: event.first - event.count / 3, count: width)
        logicView = view
    }

    func identifyBus() {
        guard !locked else { return }
        plot = .logic
        busAcquisition=false
        let source = page, range = gateRange, settings = logic
        detecting = true
        status = L("Identifying protocol and pins…")
        Task {
            defer { detecting = false }
            do {
                let scan = try await Task.detached(priority: .userInitiated) {
                    try LogicDetection(frame: source.frame, range: range, channels: Array(source.frame.channels.prefix(4)),
                                       settings: settings)
                }.value
                guard plot == .logic,page.id == source.id, gateRange == range, logic == settings else {
                    status = L("Selection or settings changed. Run detection again.")
                    return
                }
                detection = DeskDetection(id: source.id, range: range, options: settings, scan: scan)
                if let best = scan.identified {
                    useCandidate(best)
                } else {
                    status = scan.candidates.isEmpty ? L("Insufficient evidence to identify the protocol.") : L("Multiple matches. Check the candidate protocols and pins.")
                }
            } catch {
                status = L("Protocol detection incomplete")
                self.error = error.scopeDescription
            }
        }
    }

    func useCandidate(_ item: LogicCandidate) {
        logic = item.options
        selectedLogicIndex = nil
        logicPageAnchor = nil
        logicView = nil
        status = L("{0} · {1} · score {2}%", item.options.bus.title, item.options.names.joined(separator: " / "), Int(item.confidence * 100))
        if item.evidence["ambiguity"] == "spiDataDirection" { status += L(" · Check MOSI / MISO direction") }
    }

    func swapSPIData() {
        guard !locked, let swapped = logic.swappedSPI else { return }
        logic = swapped
        status = L("SPI lines swapped · MOSI {0} · MISO {1}", swapped.data, swapped.secondary ?? "")
    }

    func turnLogicPage(_ offset: Int, selecting: Int? = nil) {
        guard let report = logicReport, offset >= 0, offset < report.total else { return }
        selectedLogicIndex = selecting
        logicPageAnchor = (gateRange, offset)
        logicView = nil
    }

    func jumpLogicError() {
        guard let index = logicReport?.firstErrorOffset else { return }
        if let report = logicReport, report.events.indices.contains(index - report.offset) {
            focusLogicEvent(index)
        } else {
            turnLogicPage(index / 96 * 96, selecting: index)
        }
    }

    func focusLogicEvent(_ index: Int) {
        selectedLogicIndex = index
        guard let event = selectedLogicEvent else { return }
        let width = min(gateRange.count, max(48, event.count * 3))
        busView.set(first: event.first + event.count / 2 - width / 2, count: width)
        busAcquisition=false
    }

    /// Keep the event boundaries on the original time axis. The protocol
    /// viewport is independent of the analog measurement gate.
    func showLogicInTime() {
        guard let event = selectedLogicEvent else { return }
        let bounds = recordRange
        guard bounds.contains(event.first), bounds.contains(event.first + event.count - 1) else { return }
        select(logic.data)
        for name in logic.names { hidden.remove(name) }
        viewport = ScopeViewport(bounds)
        let width = min(bounds.count, max(48, event.count * 3))
        viewport.set(first: event.first + event.count / 2 - width / 2, count: width)
        a = event.first
        b = event.first + event.count - 1
        cursors = true
        selectPlot(.time)
        status = "\(logic.bus.title) · \(event.displayValue)"
    }
}
