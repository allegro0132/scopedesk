import Foundation

/// A preview of NI's cold-start, per-input configuration on a virtual bus.
/// No physical channels, DAC values, register writes or clock are selected here.
struct FrontEndPlan: Encodable {
    struct Preset: Encodable {
        let requested: Channel
        let maximumAbsOffsetV: Double
        let rangeID, couplingID, bandwidthID: Int
        let virtualWord37: UInt64
        let localLatch: Int
        let firstTimerUS: Int

        init(_ input: Channel, name: String) throws {
            try input.validate(name)
            let ac = input.coupling == .AC
            let settings = PXIeTomicInput(ohm:UInt32(input.impedanceOhm), ac:ac ? 1:0,
                filterMHz:UInt32(input.bandwidthMHz), rangeMV:UInt32((input.rangeVpp*1000).rounded()),
                offsetV:input.offsetV)
            var relay = PXIeTomicRelay()
            guard let limit = Channel.offsets[input.impedanceOhm]?[input.rangeVpp],
                  pxieTomicRelay(settings, &relay) != 0 else {
                throw ScopeError("No 5160 front-end data for this range on \(name)")
            }
            requested = input
            maximumAbsOffsetV = limit
            rangeID = Int(relay.rangeID)
            bandwidthID = Int(relay.bandwidthID)
            couplingID = ac ? 1:0
            virtualWord37 = relay.word
            localLatch = Int(relay.latch)
            firstTimerUS = Int(relay.firstTimerUS)
        }
    }

    let model = "NI PXIe-5160"
    let device = "1093:c4c4"
    let subsystem = "1093:76d0"
    let productKey = "0x76d0c4c4"
    let source = "NI-SCOPE 26.8 virtual bus"
    let applied = false
    let physicalChannelsVerified = false
    let calibrated = false
    let offsetDACResolved = false
    let channels: [String: Preset]

    init(_ settings: ScopeSettings) throws {
        _ = try settings.plan()
        var result = [String: Preset]()
        for (name, input) in settings.channels where input.enabled {
            result[name] = try Preset(input, name: name)
        }
        channels = result
    }
}
