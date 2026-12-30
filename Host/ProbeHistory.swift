// The v309 driver publishes these capabilities with a successful table read.
// Their names share a prefix with Live receipts, but they are not acquisitions.
enum ProbeCapabilities {
    static let live:[String:Int] = [
        "LiveIOProtocol":2, "LiveBandProtocol":1, "LiveClockProtocol":2,
        "LiveStepPilotProtocol":Int(PXIeLiveStepPilotProtocol),
        "LivePilotProtocol":Int(PXIeLivePilotProtocol),
        "LivePhaseProtocol":Int(PXIeLivePhaseVersion),
        "LiveBusPassiveDMA":Int(PXIeLiveBusPassiveDMAProtocol),
        "LiveBusDMA":Int(PXIeLiveDMAProtocol),
        "LiveBusOverlap":Int(PXIeLiveBusOverlapProtocol),
        "LiveBusProtocol":Int(PXIeLiveBusProtocol)
    ]
    static let calibration = live.merging([
        "VolatileCalProtocol":1, "VolatileBandCalProtocol":1, "ClockInputProtocol":2,
        "TemperatureProtocol":1, "ToneProtocol":Int(PXIeToneVersion),
        "ACBurstProtocol":Int(PXIeACBurstVersion), "ADCMapProtocol":Int(PXIeADCMapVersion),
        "PanelOutputProtocol":Int(PXIePanelVersion), "SyncPulseProtocol":Int(PXIeSyncPulseVersion),
        "ParallelBuffer":1, "BufferBlockProtocol":1, "FleetReadbackExit":0
    ]) { _,new in new }
}

extension Dictionary where Key == String, Value == Int {
    func hasLiveActivity(_ key: String) -> Bool {
        guard key.hasPrefix("Live") else {return false}
        switch key {
        case "LiveRefProtocol": return self[key] != Int(PXIeLiveRefVersion)
        case "LiveRefInFlight": return self[key] != 0
        default:
            guard let expected=ProbeCapabilities.live[key] else {return true}
            return self["CalReady"] != 1 || self[key] != expected
        }
    }
}
