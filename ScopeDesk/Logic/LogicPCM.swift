import Foundation

/// Constant-size link back to scope_decode. The stride is the number of
/// transmitted slots, even if only one of them was extracted. Leading
/// partial groups can move the first event by fewer than a complete frame.
struct PCMEventMap: Encodable, Sendable {
    let stride: Int
    let offsets: [String: Int]

    init?(_ frame: ScopeFrame) {
        let fields = frame.metadata.details
        guard frame.metadata.format == "pcm", frame.first < Waveform.maxSamples,
              let width = fields["slots"].flatMap(Int.init), (2...32).contains(width),
              let start = fields["firstEventOffset"].flatMap(Int.init), (0..<Waveform.maxSamples).contains(start),
              start + (frame.first + frame.count) * width <= Waveform.maxSamples else { return nil }
        var positions = [String: Int]()
        for name in frame.channels {
            guard name.hasPrefix("PCM"), let slot = Int(name.dropFirst(3)), (0..<width).contains(slot) else { return nil }
            positions[name] = start + frame.first * width + slot
        }
        stride = width
        offsets = positions
    }
}

/// Convert a bus capture to an independent, normalized sample grid. One bad
/// interior frame invalidates the conversion: silently joining its neighbours
/// would alter the measured spectrum. The original capture remains untouched.
extension LogicInput {
    func pcm(frame: ScopeFrame, options: LogicOptions, slotIndices: [Int]? = nil,
             nominalRateHz: Double? = nil) throws -> ScopeFrame {
        guard options.bus.audio else { throw ScopeError(L("PCM extraction requires I²S, LJ, RJ, or TDM.")) }
        let report = try decode(options, offset: 0, limit: 0)
        guard let slots = report.details["slots"].flatMap(Int.init), (2...32).contains(slots),
              let bits = report.details["wordBits"].flatMap(Int.init), (8...32).contains(bits),
              let measured = report.details["sampleRateHz"].flatMap(Double.init), measured.isFinite, measured > 0 else {
            throw ScopeError(L("Could not determine the audio timebase or slot layout. Check synchronization, word length, and slot count."))
        }
        let selected = slotIndices ?? Array(0..<slots)
        guard (1...8).contains(selected.count), Set(selected).count == selected.count,
              selected.allSatisfy({ (0..<slots).contains($0) }) else {
            throw ScopeError(L("Select 1 to 8 distinct slots from 0 through {0}.", slots - 1))
        }
        let rate = nominalRateHz ?? measured
        guard rate > 0, rate.isFinite, abs(rate / measured - 1) <= 0.05 else {
            throw ScopeError(L("The specified PCM sample rate must be within 5% of the measured sync rate. Check the timebase."))
        }
        let sink = PCMCollector(slots: slots, bits: bits, selected: selected)
        _ = try decode(options, offset: 0, limit: 0, consumer: sink)
        try sink.finish()
        guard let first = sink.start, let last = sink.end, let index = sink.firstFrame,
              let eventOffset = sink.firstEvent else {
            throw ScopeError(L("No complete PCM frames were found."))
        }
        let firstEdge = range.lowerBound + first
        let lastEdge = range.lowerBound + last
        guard frame.first <= Int.max - lastEdge else { throw ScopeError(L("The source sample index is out of range.")) }
        // PCM channels are simultaneous even when their data bits arrive
        // sequentially. The first slot's MSB is the common time reference.
        let start = (frame.startS ?? Double(frame.first) / rateHz) + Double(firstEdge) / rateHz
        let names = selected.map { "PCM\($0)" }
        let columns = Dictionary(uniqueKeysWithValues: zip(names, sink.values))
        let count = sink.values[0].count
        var details = ["protocol": options.bus.rawValue, "wordBits": String(bits), "slots": String(slots),
                       "slotIndices": selected.map(String.init).joined(separator: ","),
                       "sampleRateHz": String(rate), "measuredRateHz": String(measured),
                       "rateSource": nominalRateHz == nil ? "measured" : "nominal",
                       "sourceRateHz": String(rateHz), "suppliedRate": String(suppliedRate),
                       "sourceFirst": String(frame.first + firstEdge), "sourceLast": String(frame.first + lastEdge),
                       "inputFirst": String(firstEdge), "inputLast": String(lastEdge),
                       "inputGateFirst": String(range.lowerBound), "inputGateCount": String(range.count),
                       "firstEventOffset": String(eventOffset),
                       "firstFrame": String(index), "skippedBoundaryFrames": String(sink.skipped),
                       "normalization": "signed/2^(wordBits-1)", "timeReference": "slot0MSB",
                       "sourceFormat": frame.metadata.format]
        for key in ["slotBits", "bitDelay", "sampleEdge", "frameActiveLow", "bitClockHz", "skippedPrefixBits"] {
            details[key] = report.details[key]
        }
        for slot in selected { details["PCM\(slot)"] = options.bus == .tdm ? "slot\(slot)" : slot == 0 ? "left" : "right" }
        return try ScopeFrame(channels: names, values: columns, unit: "FS", startS: start, intervalS: 1 / rate,
                              source: options.bus.sourceLabel + " PCM · " + frame.source,
                              metadata: .init(format: "pcm", origin: frame.metadata.origin,
                                              totalSamples: count, details: details))
    }
}

/// Synchronous consumer. No per-event objects are retained, even for a very
/// long TDM record. Validate all transmitted slots before emitting a frame.
private final class PCMCollector: LogicEventConsumer, @unchecked Sendable {
    let slots, bits: Int
    let scale: Double
    let selected: [Int]
    private(set) var values: [[Double]]
    private(set) var start, end, firstFrame, firstEvent: Int?
    private var eventCount = 0, groupOffset = 0
    private(set) var skipped = 0
    private var group: Int?
    private var begin = 0, last = 0
    private var words = [Double]()
    private var damaged = false, partial = false
    private var problem: String?

    init(slots: Int, bits: Int, selected: [Int]) {
        self.slots = slots
        self.bits = bits
        scale = Double(1 << (bits - 1))
        self.selected = selected
        values = selected.map { _ in [] }
        words.reserveCapacity(slots)
    }

    func consume(_ event: LogicEvent) {
        guard problem == nil else { return }
        guard let index = event.fields["frame"].flatMap(Int.init),
              let slot = event.fields["slot"].flatMap(Int.init), (0..<slots).contains(slot) else {
            problem = L("Invalid audio frame or slot number.")
            return
        }
        if group != index {
            flush(final: false)
            if let group, group + 1 != index { problem = L("An audio frame is missing within the PCM stream.") }
            group = index
            begin = event.first
            groupOffset = eventCount
            words.removeAll(keepingCapacity: true)
            partial = slot != 0
            damaged = false
        }
        eventCount += 1
        if !partial && words.count != slot { damaged = true }
        last = event.first + event.count - 1
        if event.errors.contains(where: { $0 != "truncated" && $0 != "truncatedFrame" }) { damaged = true }
        if !event.errors.isEmpty { partial = true }
        if event.kind == "sample", let sample = event.fields["sample"].flatMap(Int.init),
           event.fields["bits"] == String(bits), Double(sample) >= -scale, Double(sample) < scale {
            words.append(Double(sample) / scale)
        } else { partial = true }
    }

    private func flush(final: Bool) {
        guard let group, problem == nil else { return }
        if damaged {
            problem = L("PCM frame {0} has timing or sampling errors. Check the source waveform in the protocol events.", group + 1)
        } else if partial || words.count != slots {
            if final || (group == 0 && firstFrame == nil) { skipped += 1 }
            else { problem = L("PCM frame {0} is incomplete. Continuous extraction cannot proceed.", group + 1) }
        } else {
            if start == nil {
                start = begin
                firstFrame = group
                firstEvent = groupOffset
            }
            for i in selected.indices { values[i].append(words[selected[i]]) }
            end = last
        }
    }

    func finish() throws {
        flush(final: true)
        if let problem { throw ScopeError(problem) }
    }
}
