import Foundation

/// Only the two-input 5160 has a dedicated TRIG jack. A preview is scoped
/// to the exact slot and attachment. It has no hardware or acquisition API.
struct DeskTriggerJack:Equatable,Sendable {
    let card:String
    let endpoint:InstrumentStatus.Card.Attachment
    let binding:DeskBinding

    init?(_ devices:DeskDevices) {
        guard devices.displaying,devices.trigger,let card=devices.selectedCard,
              let item=devices.current,item.channels==2,item.revision==0,
              let binding=devices.observation.binding,
              binding.nodes.indices.contains(devices.selected),
              binding.nodes[devices.selected]==item.attachment else {return nil}
        self.card=card
        self.endpoint=item.attachment
        self.binding=binding
    }
}

/// TRIG uses whole millivolts and its own comparator. In particular, none
/// of the CH0/CH1 1/2000 steps, offsets or trigger drafts apply to it.
struct DeskJackThreshold:Equatable {
    var fifty=false
    var ac=false
    var rising=true
    var level="0"
    var automatic=true
    var width="100"
    var limit:Int {fifty ? 2500:5000}

    /// Canonical integer mV. Reject incomplete edits and oversized values
    /// before arithmetic. The CLI parser still owns the final validation.
    private func integer(_ s:String) -> Int? {
        guard s.utf8.count<=6,let n=Int(s),String(n)==s else {return nil}
        return n
    }

    var limits:ClosedRange<Int>? {
        if automatic {return -limit...limit}
        guard let w=integer(width),(1...2*limit).contains(w) else {return nil}
        return rising ? (-limit+w)...limit : (-limit)...(limit-w)
    }

    var selected:Int? {
        guard let n=integer(level),limits?.contains(n)==true else {return nil}
        return n
    }

    func request(_ card:String) -> TomicBNCRequest? {
        guard selected != nil else {return nil}
        return TomicBNCRequest(arguments:[card,fifty ? "50":"1000000",ac ? "ac":"dc",
            rising ? "rising":"falling",level,automatic ? "auto":width])
    }

    /// With automatic hysteresis, only the card table can supply an estimate.
    var requestedReturn:Int? {
        guard !automatic,let mv=selected,let w=integer(width) else {return nil}
        return rising ? mv-w:mv+w
    }

    func fraction(_ mv:Double) -> Double {
        0.5-mv/Double(2*limit)
    }

    func level(at fraction:Double) -> Int? {
        guard fraction.isFinite,let bounds=limits else {return nil}
        let n=Int(((0.5-max(0,min(1,fraction)))*Double(2*limit)).rounded())
        return min(bounds.upperBound,max(bounds.lowerBound,n))
    }

    mutating func move(to fraction:Double) {
        if let n=level(at:fraction) {level=String(n)}
    }

    mutating func adjust(_ direction:Int) {
        guard direction == -1 || direction==1,let n=selected,limits?.contains(n+direction)==true else {return}
        level=String(n+direction)
    }
}

@MainActor
extension DeskModel {
    func currentJackTable(_ jack:DeskTriggerJack) -> DeskCalibrationSource? {
        guard DeskTriggerJack(devices)==jack,!waitingForDevice,!devices.rechecking,
              let hardware,hardware==devices.observation.trusted,
              let profile=sdProfiles.first(where:{$0.card==jack.card}) else {return nil}
        return DeskCalibrationSource.current(profile,card:jack.card,observation:devices.observation)
    }

    func showSampleInput(_ input:Int,from jack:DeskTriggerJack) {
        guard !locked,!waitingForDevice,!devices.rechecking,!devices.scanning,
              (0...1).contains(input),DeskTriggerJack(devices)==jack else {return}
        focusDevice(devices.selected,input:input)
        devices.jump=DeskDeviceJump(place:.module)
    }
}
