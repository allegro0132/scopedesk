import Foundation

struct LiveRefIO: Equatable, Sendable, Encodable {
    enum Source:UInt32,Sendable,Encodable,CaseIterable {case local,trig,pfi0,pfi1,pfi0Fine}
    enum Bus:UInt32,Sendable,Encodable {case source=1,listener=2}
    var bus:Bus?
    enum Reject:UInt32,Sendable,Encodable,CaseIterable {case off,high,low}
    enum Event:UInt32,Sendable,Encodable,CaseIterable {
        case off,advanceReady,startReady,started,done,endRecord,armReady,referenceReady,running,active,reference
        var argument:String {
            ["off","advance-ready","start-ready","started","done","end-record","arm-ready","reference-ready",
             "acquisition-running","acquisition-active","reference-trigger"][Int(rawValue)]
        }
    }
    var source:Source = .local
    var reject:Reject = .off
    var event:Event = .off
    var pin:UInt32=0
    var clockOut=false
    var clockPilot=false
    var stepPilot=false
    var clockInput:ClockCheck.Request?
    var oneChannel:OneChannel?
    var dcSlot:UInt32?=nil
    // Missing on existing 20 MHz recordings. Never infer a wider filter
    // from the signal, the requested trigger source or a clock word.
    var bandMHz:UInt32?=nil
    var bandwidth:Int {Int(bandMHz ?? 20)}
    var frontPreset:TomicFrontPreset? {TomicFrontPreset(rangeMV:1000,bandMHz:bandwidth)}
    var coarse:Bool {bus == .listener || source == .pfi0 || source == .pfi1}
    var digital:Bool {coarse || source == .pfi0Fine}
    var inputPin:UInt32? {digital && bus != .listener ? (source == .pfi1 ? 1:0):nil}
    var needsIO2:Bool {source == .pfi0Fine || event.rawValue>7}
    var localComparator:Bool {bus != .listener && source == .local && reject == .off && clockInput==nil && oneChannel==nil}
    static func calibrationBand(_ band:UInt32?)->Bool {band==nil || band==175 || band==300}
    var analogCorrection:Bool {
        if oneChannel != nil {return key != .max && frontKey==0}
        return localComparator && Self.calibrationBand(bandMHz)
    }
    var wideSweep:Bool {bus==nil && bandMHz != nil && analogCorrection && dcSlot==nil && !drives && pin==0}
    var drives:Bool {event != .off || clockOut}
    var key:UInt32 {
        if stepPilot {
            guard bus == .source,!drives,!clockPilot,pin==0,dcSlot==nil,localComparator,
                  Self.calibrationBand(bandMHz) else {return UInt32.max}
            return pxieLiveStepPilotKey(bandMHz ?? 20)
        }
        if clockPilot {
            guard bus == .source,clockOut,event == .off,pin==0,clockInput==nil,oneChannel==nil,dcSlot==nil,
                  source == .local,reject == .off,bandMHz==nil else {return UInt32.max}
            return UInt32(PXIeLivePilotRoute)
        }
        if let bus {
            guard event == .off,pin==0,!clockOut,clockInput==nil,oneChannel==nil,dcSlot==nil,
                  Self.calibrationBand(bandMHz) else {return UInt32.max}
            return pxieLiveBusKey(bus.rawValue,source.rawValue,reject.rawValue,bandMHz ?? 20)
        }
        let io=pxieLiveIOKey(source.rawValue,reject.rawValue,pin,event.rawValue,clockOut ? 1:0)
        if let oneChannel {
            return divider==1 && io==0 && dcSlot==nil && clockInput==nil && Self.calibrationBand(bandMHz) ?
                oneChannel.key(bandMHz ?? 20):UInt32.max
        }
        if let clockInput {return io==0 && dcSlot==nil && bandwidth==20 ? clockInput.key:UInt32.max}
        guard let dcSlot else {return pxieLiveIOWithBand(io,bandMHz ?? 20)}
        guard Self.calibrationBand(bandMHz) else {return UInt32.max}
        return io==0 ? pxieLiveDCWithBand(dcSlot,bandMHz ?? 20):UInt32.max
    }
    // The part of the route that selects a comparator or a front panel pin.
    var frontKey:UInt32 {clockInput != nil ? 0:oneChannel==nil ? key:pxieLiveOneFront(key)}
    var dcMoves:Int {dcSlot==nil || dcSlot==3 ? 0:2}
    var divider:Int=1
    /// The default inputs and outputs, at any rate.
    var ratedOnly:Bool {
        var same=self
        same.divider=1
        return same==LiveRefIO()
    }
    var levelScale:Int {source == .trig ? 10:1}
    var baseClock:Int {clockInput?.source.mux ?? 0x10df}
    var clock:Int {
        let selected=source == .pfi0Fine ? (baseClock & ~0x340):(baseClock | (digital ? 0:0x100))
        return selected & ~(clockOut ? 4:0)
    }
    var sampleNS:Double {oneChannel != nil ? OneChannel.sampleNS:clockInput.map {1e9/Double($0.rate)} ?? Double(divider)*0.4}
    var eventBytes:Int {coarse ? 32:40}
    func label(_ input:Int)->String {
        if bus == .listener {return "PXI_Trig0"}
        switch source {
        case .local:return "CH \(input)"
        case .trig:return "TRIG"
        case .pfi0,.pfi0Fine:return "PFI 0"
        case .pfi1:return "PFI 1"
        }
    }
}

/// A single card's comparator, rearmed only after the previous STOP.
/// Only a disconnected comparator input may receive a diagnostic step.
struct LiveRefSettings: Equatable, Sendable {
    static func automaticBus(_ p:[String:Int])->Bool {
        p["PassiveTriggerProtocol"]==1 && p["PassiveBusProtocol"]==Int(PXIePassiveBusProtocol) &&
            p["LiveIOProtocol"]==2 && p["LiveBusProtocol"]==Int(PXIeLiveBusProtocol) &&
            p["LiveRefProtocol"]==Int(PXIeLiveRefVersion)
    }
    // Check the same input path before arming and after the final DMA receipt.
    func matchesFront(_ row:[String:Int])->Bool {
        guard let preset=io.frontPreset else {return false}
        let passive=SD200Target.passiveReady(row)
        let routed=row["RoutedLoadProtocol"]==1
        if loadMask != 0 {
            guard row["LiveLoadProtocol"]==1,choice != nil,
                  routed || (passive && io.key==0) else {return false}
        }
        let single=io.oneChannel != nil && batch
        if single && (!OneChannel.supportsRing(row) || !RecordRing.passive(self) || choice==nil) {return false}
        guard !grouped || (row["MultiRecordGroupProtocol"]==Int(PXIeRecordGroupProtocol) &&
            (single || (row["PassiveTriggerProtocol"]==1 && (passive || (routed && (loadMask != 0 || io.bus != nil)))))) else {return false}
        if row["PassiveTriggerProtocol"]==1 && SD200Target.passiveReady(row) {
            return preset.field==PXIeRollingFront && !diagnostic && hold && batch &&
                !io.drives && io.dcSlot==nil && io.clockInput==nil && !io.clockPilot && !io.stepPilot &&
                (io.bus==nil || (Self.automaticBus(row) && (grouped || io.divider==1) &&
                  quarter>0 && !traverse && !incompleteTest && choice != nil))
        }
        return TomicFrontPreset(snapshot:row)==preset
    }

    // Archives from builds through 412 used a 16K arm and a separate
    // length. New records always carry their actual length in points.
    var residentPoints=PXIeDeepGroups*2
    var isDeepArm:Bool {
        (PXIeDeepMinGroups*2...PXIeDeepGroups*2).contains(residentPoints) &&
        residentPoints.nonzeroBitCount==1 && points==16384 && quarter>0 && hold && batch && !dual && !diagnostic && !traverse &&
        io.ratedOnly && choice != nil
    }
    /// Samples of a deep record in front of the trigger, per input.
    var residentBefore:Int {before(residentPoints,deep:true)}
    // Deep records keep their point count at every rate, so the time on
    // both sides of REF grows with the divider. Eight groups per 6.4 ns
    // tick before division. Same integer rules as the driver.
    var deepFillTicks:UInt64 {UInt64(residentBefore/16)*UInt64(io.divider)}
    var deepTailTicks:UInt64 {UInt64((residentPoints-residentBefore)/16)*UInt64(io.divider)}
    var deepFillUS:Int {Int((deepFillTicks*4+624)/625)}
    var deepTailUS:Int {Int((deepTailTicks*4+624)/625)}
    /// The pretrigger part fills first, then the trigger window opens for its
    /// full length. At 2.5 GS/s both share the original four seconds.
    var deepPaced:Bool {io.divider>1}
    var deepDriftUS:Int {deepPaced ? deepTailUS/1024+1:0}
    var deepDeadlineUS:Int {deepPaced ? deepFillUS+PXIeLiveRefHoldUS:PXIeLiveRefHoldUS-deepTailUS}
    var deepGraceUS:Int {20000+deepTailUS+deepDriftUS}
    /// Rate and free position, with one spelling for every request.
    private var routeTag:UInt32 {
        PXIeLiveRefRate(UInt32(clamping:io.divider),UInt32(clamping:quarter),UInt32(clamping:permille))
    }
    /// The optional rate, position and trigger routing for any record.
    var route:UInt64? {
        guard pxieTriggerDivider(UInt32(clamping:io.divider)) != 0 else {return nil}
        let word=UInt64(routeTag)<<32 | UInt64(io.key)
        return word==0 ? nil:word
    }
    let id:FleetBinding
    let input:Int
    let rising:Bool
    let steps:Int
    let points:Int
    var diagnostic=false
    var hold=false
    var batch=false
    var traverse=false
    var correction:LiveRefCorrection?
    // Zero retains the original long FPGA setup, including calibration.
    // A short record has an independently selected position in each lease.
    // One to three are the fixed positions at 25, 50 and 75%. Four takes the
    // position from `permille`, which is zero otherwise.
    var quarter=0
    var permille=0
    /// Trigger position in 1/1000 of the record. Set it instead of the two
    /// values above: every position has exactly one spelling.
    var position:Int {
        get {quarter==PXIeFreePosition ? permille:quarter*250}
        set {
            let preset=[250,500,750].contains(newValue)
            quarter=preset ? newValue/250:PXIeFreePosition
            permille=preset ? 0:newValue
        }
    }
    var freePosition:Bool {quarter==PXIeFreePosition}
    /// `pre50` or `pre12.5` on the command line. One spelling per position.
    static func position(_ word:String)->Int? {
        guard word.hasPrefix("pre"),let percent=Double(word.dropFirst(3)),(0...100).contains(percent) else {return nil}
        let n=Int((percent*10).rounded())
        return word=="pre\(n/10)"+(n%10==0 ? "":".\(n%10)") ? n:nil
    }
    // Calibration and tests keep the positions they were verified at.
    private var placed:Bool {
        guard freePosition else {return (0...3).contains(quarter) && permille==0}
        return (0...1000).contains(permille) && ![250,500,750].contains(permille) && hold && !diagnostic &&
            !traverse && !incompleteTest && !io.clockPilot && !io.stepPilot
    }
    /// The FPGA counts ticks of 16 samples. Same rounding as in the driver.
    private func before(_ points:Int,deep:Bool)->Int {
        Int(pxieLivePretrigger(UInt32(clamping:points/2),UInt32(clamping:position),deep ? 1:0))*2
    }
    var hysteresis:InputHysteresis = .automatic
    var dual=false
    var incompleteTest=false
    var holdoff:InputHoldoff = .off
    var io=LiveRefIO()
    var loadMask=0
    var recordRoute:UInt64? {
        guard loadMask != 0 else {return route}
        guard let mask=UInt32(exactly:loadMask) else {return nil}
        let wire=pxieRecordLoadRoute(io.key,mask)
        guard wire != .max else {return nil}
        return UInt64(routeTag)<<32 | UInt64(wire)
    }
    var segments:Int {dual ? 2:1}
    var headerWords:Int {dual && !grouped ? PXIeLiveRefPairWords:PXIeLiveRefWords}
    var diagnosticSteps:Int {diagnostic ? (incompleteTest ? 1:segments):0}
    var source:LiveRefComparator {LiveRefComparator(input:input,rising:rising)}
    // Explicit widths must leave the requested reset threshold within
    // 27.5% before adding the per-card comparator margin.
    static func stepRange(rising:Bool,hysteresis:InputHysteresis)->ClosedRange<Int> {
        let limit=min(100,110-hysteresis.percent*4)
        return rising ? -limit...100 : -100...limit
    }
    static let sizes=[4096,16384,65536]
    static let largestRecord=Int(PXIeRecordMaxPoints)
    private static let dividedRates=(2...2500).reversed().filter {pxieTriggerDivider(UInt32($0)) != 0}
    static func dividers(extended:Bool)->[Int] {
        extended ? dividedRates:dividedRates.filter {pxieExtendedTriggerDivider(UInt32($0))==0}
    }
    static let largestPair=Int(PXIeRecordPairPoints)
    static let recordSizes=sizes + (18...27).map {1 << $0} + [largestPair,1<<28,largestRecord]
    /// Short captures retain the optimized Live receiver unless a grouped
    /// multi-record arm is explicitly requested.
    var compactGroup=false
    var grouped:Bool {(paged || compactGroup || (batch && io.oneChannel != nil)) && (dual || io.bus != nil)}
    var armRecords:Int {grouped ? Int(PXIeRecordGroupCount(UInt32(points),dual ? 1:0)):segments}
    var splitPair:Bool {grouped && dual && armRecords==1}
    /// Only the source comparator can suppress REF. No second onboard slot
    /// is needed to guarantee the interval when the record itself is longer.
    var holdoffTicks:UInt64 {UInt64(holdoff.us)*625/4}
    var comparatorTicks:UInt64 {io.bus == .listener || splitPair ? 0:holdoffTicks}
    var paged:Bool {PXIeRecordRingPaged(UInt32(clamping:points)) != 0}
    var visibleBefore:Int {
        if paged {
            return before(points,deep:true)
        }
        return quarter==0 ? points/2:before(points,deep:false)
    }
    // points and visibleBefore count the two-input layout. With all cores
    // on one input the same transfer holds twice as many of its samples.
    var density:Int {io.oneChannel==nil ? 1:2}
    /// Display, seek and measure in physical samples. Wire fields and slot
    /// allocation remain in the two-input units of the FPGA.
    var samples:Int {points*density}
    var sampleBefore:Int {visibleBefore*density}
    var inputs:[Int] {io.oneChannel.map {[$0.input]} ?? [0,1]}
    var transferGroups:Int {points==4096 ? PXIeStreamWindowBytes/8:points/2+PXIeStreamOverlap/8}
    /// First group of the independent second read, from the start of the
    /// frame. Longer records read again around the trigger, or at the nearer
    /// end of the frame.
    var witnessGroups:Int {
        points==4096 ? 0:min(max(0,visibleBefore/32*16-PXIeRecordPoints/2),transferGroups-PXIeWaveBytes/8)
    }
    var leadTicks:Int {paged ? (visibleBefore+Int(PXIeRecordLeadGuard))/16*io.divider:quarter==0 ? PXIeCrossPreTicks:(transferGroups+visibleBefore/2)/8*io.divider}
    var trailTicks:Int {paged ? (points-visibleBefore+Int(PXIeRecordTrailGuard))/16*io.divider:quarter==0 ? PXIeCrossPostTicks:((2*transferGroups-visibleBefore/2)/8+8)*io.divider+1}
    var deadline:InputDeadline {diagnostic && !batch ? .standard:.long}
    var levelMV:Double {Double(steps)*2.5*Double(io.levelScale)}
    var programmedMV:Double {levelMV+Double(correction?.shift(steps) ?? 0)*2.5}
    var choice:SenseChoice? {
        // The disconnected four-core check reuses the existing one-step
        // command only on the standard front, with no output or listener.
        let singleStep = diagnostic && io.oneChannel?.input==input && io.frontKey==0 &&
            points==65536 && quarter==2 && !hold && !batch && !dual &&
            !incompleteTest && hysteresis == .automatic
        guard io.key != UInt32.max,let d=UInt32(exactly:io.divider),pxieTriggerDivider(d) != 0,
              io.divider==1 || (batch && hold && quarter>0 && !diagnostic && !io.drives &&
                  io.clockInput==nil && io.dcSlot==nil && (io.bus==nil || grouped) && !io.clockPilot &&
                  !io.stepPilot && io.frontPreset != nil),
              !io.stepPilot || (input==1 && !rising && steps==16 && points==65536 && quarter==2 && !dual &&
                  diagnostic && !hold && batch && hysteresis == .automatic && correction==nil),
              !io.clockPilot || (input==0 && rising && steps==60 && points==65536 && quarter==2 && !dual &&
                  !diagnostic && hold && batch && hysteresis == .automatic && correction==nil),
              io.bus==nil || (batch && quarter>0 && !traverse && !incompleteTest &&
                  (io.bus != .listener || (rising && input==0 && !diagnostic && hold))),
              io.dcSlot==nil || (diagnostic && !dual && quarter==2 && points==65536 && !traverse &&
                                hysteresis == .automatic && !hold && batch),
              io.clockInput != nil || io.oneChannel != nil ?
                 (singleStep || (hold && (!batch ? !dual : io.oneChannel != nil && RecordRing.passive(self)) &&
                  !incompleteTest && !diagnostic && !traverse && quarter>0)):
                 (io.key==0 || (batch && quarter>0 && !incompleteTest && (!diagnostic || io.localComparator)) ||
                    (traverse && io.wideSweep && !batch && !hold && !dual && quarter==0 &&
                     points==65536 && hysteresis == .automatic)),
              io.source == .local || input==0,
              !io.digital || (steps==0 && hysteresis == .automatic),
              io.analogCorrection || correction==nil else {return nil}
        guard id.valid,Self.sizes.contains(points) || (paged && RecordRing.passive(self)),
              !compactGroup || (!paged && RecordRing.passive(self)),placed,!batch || (diagnostic != hold && !traverse),
              !dual || (batch && quarter>0),
              holdoff == .off || (dual && holdoff.fits(.two,deadline:.long)),
              !incompleteTest || (dual && diagnostic),
              !traverse || (diagnostic && (-24...24).contains(steps)),
              !diagnostic || (!hold && (traverse || steps==(rising ? -16:16))),
              let preset=io.frontPreset else {return nil}
        guard Self.stepRange(rising:rising,hysteresis:hysteresis).contains(steps) else {return nil}
        if diagnostic && hysteresis != .automatic {
            // Reserve clearance below the offset step for the reset DAC.
            guard traverse,(rising ? -steps:steps)+4*hysteresis.percent<=28 else {return nil}
        }
        if let correction {
            guard correction.covers(steps),source==correction.source,correction.bandMHz==io.bandMHz,
                  correction.quadInput==io.oneChannel?.input,!diagnostic else {return nil}
        }
        guard let position=TomicPosition(0,0,loadMask:loadMask),
              loadMask==0 || (hold && batch && !diagnostic && !traverse && !incompleteTest &&
                quarter>0 && correction==nil && !io.drives && io.clockInput==nil && io.dcSlot==nil &&
                !io.clockPilot && !io.stepPilot && recordRoute != nil) else {return nil}
        return SenseChoice.request(rangeMV:1000,input:input,rising:rising,
                                   steps:steps+(correction?.shift(steps) ?? 0),settings:position,hysteresis:hysteresis,preset:preset)
    }
    func request(_ ordinal:Int,multiRecord:Bool=false) throws -> UInt64 {
        guard loadMask==0 || multiRecord,(!paged && !grouped && (!batch || io.oneChannel==nil)) || multiRecord,let number=UInt32(exactly:ordinal),let full=choice?.key else {throw LiveRefFrame.invalid}
        let key=full & 0xffff
        let token=batch ? PXIeLiveRefBatch(number,UInt32(key),paged ? 4:UInt32(points/4096),diagnostic ? 1:0) :
            traverse ? PXIeLiveRefSpan(number,UInt32(key),UInt32(points/4096)) :
            hold ? PXIeLiveRefHold(number,UInt32(key),UInt32(points/4096)) :
            PXIeLiveRefRequest(number,UInt32(key),UInt32(points/4096),diagnostic ? 1:0)
        let positioned=PXIeLiveRefPosition(token,UInt32(quarter))
        let request=dual ? PXIeLiveRefHoldoff(positioned,incompleteTest ? 1:0,UInt32(holdoff.rawValue)):positioned
        guard request != 0 else {throw LiveRefFrame.invalid}
        return request
    }
}

/// The displayed record keeps the hardware REF at the requested position
/// even when zoomed. With no zoom keep both end samples and the real
/// fractional TDC offset. A cursor uses the same left edge as the path.
struct LiveRefAxis {
    let zero,left,width:Double
    let sampleNS:Double
    var marker:Double {(zero-left)/width}
    // Use the visible division, never the original record length. Keep
    // the cursor at 1 ps precision even after changing the graticule unit.
    var scale:(unit:String,ns:Double,places:Int) {
        let d=width*sampleNS/10
        if d>=1e9 {return ("s",1e9,12)}
        if d>=1e6 {return ("ms",1e6,9)}
        if d>=1e3 {return ("µs",1e3,6)}
        return ("ns",1,3)
    }
    var division:Double {width*sampleNS/(10*scale.ns)}
    var zeroLabel:String {"0 "+scale.unit}
    func label(_ position:Double)->String {
        String(format:division>=10 ? "%+.1f":"%+.2f",timeNS(position)/scale.ns)
    }
    func cursorLabel(_ sample:Int)->String {
        String(format:"%+.*f",Int32(scale.places),tickNS(sample)/scale.ns)+" "+scale.unit
    }
    init(_ setup:LiveRefSettings,frame:LiveRefFrame?,zoom:Int,offsetPS:Double?=nil,leader:LiveRefAxis?=nil) {
        let source=frame?.settings ?? setup
        sampleNS=source.io.sampleNS
        let total=Double(source.points*source.density)
        let before=Double(source.visibleBefore*source.density)
        let shift=offsetPS.flatMap { $0.isFinite && abs($0)<204800 ? $0: nil } ?? 0
        zero=(frame?.zero ?? before)-shift/(sampleNS*1000)
        width=total/Double(max(1,zoom))
        // A calibrated receiver can have a leading/trailing gap. Leave
        // that interval blank instead of clamping away its time shift.
        let edge=zero+(leader.map{$0.left-$0.zero} ?? (-width*before/total))
        left=offsetPS==nil ? min(total-width,max(0,edge)):edge
    }
    func sample(_ position:Double,count:Int)->Int {
        max(0,min(count-1,Int((left+position*width).rounded())))
    }
    func timeNS(_ position:Double)->Double {(left+position*width-zero)*sampleNS}
    func tickNS(_ sample:Int)->Double {(Double(sample)-zero)*sampleNS}
    func visibleSample(_ position:Double,count:Int)->Int? {
        let i=Int((left+position*width).rounded())
        return (0..<count).contains(i) ? i:nil
    }
}

/// One pointer for the visible pair. Only a qualified common axis may
/// project it onto the other panel. The sample index always comes from
/// the local array, so the blank interval remains blank at every zoom.
struct LiveRefCursor:Equatable,Sendable {
    private(set) var owner:FleetBinding?
    private var fraction:Double?
    private var peer:FleetBinding?
    mutating func hover(on id:FleetBinding,peer:FleetBinding?,at x:Double?) {
        if let x,x.isFinite,(0...1).contains(x) {
            owner=id;self.peer=peer;fraction=x
        } else if owner==id {
            owner=nil;self.peer=nil;fraction=nil
        }
    }
    func position(on id:FleetBinding,pairedWith other:FleetBinding?)->Double? {
        guard let owner,owner==id || (other==owner && peer==id) else {return nil}
        return fraction
    }
}

/// Driver monotonic microseconds. No clock conversion to wall time or
/// assumption that a software poll marks the exact analog transition.
struct LiveRefCycle:Codable,Sendable,Equatable {
    let firstOrdinal,leaseFirst,ordinal:Int
    let leaseBeganUS:UInt64
    let renewalOffered:Bool
    let beganUS,armedUS,observedUS,capturedUS,readUS,publishedUS:UInt64
    let readyDelayUS,diagnosticBiasUS:UInt32
    var readoutUS:UInt64 {readUS-capturedUS}
    init(_ t:PXIeLiveRefTrailer,first:Int,ordinal:Int) throws {
        guard t.firstOrdinal==first,t.ordinal==ordinal,first>0,first<=ordinal,
              t.leaseFirst>=first,t.leaseFirst<=ordinal,ordinal-Int(t.leaseFirst)<PXIeLiveRefBatchLimit,
              t.leaseBeganUS>0,t.leaseBeganUS<=t.beganUS,t.beganUS<t.armedUS,
              t.armedUS<=t.observedUS,t.observedUS<=t.capturedUS,t.capturedUS<=t.readUS,
              t.readUS<=t.publishedUS,t.publishedUS-t.beganUS<=10_000_000,
              t.readyDelayUS<=t.observedUS-t.armedUS,t.renewalOffered<=1 else {throw LiveRefFrame.invalid}
        firstOrdinal=first
        self.ordinal=ordinal
        leaseFirst=Int(t.leaseFirst)
        leaseBeganUS=t.leaseBeganUS
        renewalOffered=t.renewalOffered==1
        beganUS=t.beganUS;armedUS=t.armedUS;observedUS=t.observedUS
        capturedUS=t.capturedUS;readUS=t.readUS;publishedUS=t.publishedUS
        readyDelayUS=t.readyDelayUS
        diagnosticBiasUS=t.diagnosticBiasUS
    }
    func gap(after prior:Self) -> UInt64? {
        guard beganUS>=prior.publishedUS,armedUS>=prior.observedUS,ordinal==prior.ordinal+1 else {return nil}
        if firstOrdinal != prior.firstOrdinal || prior.renewalOffered {
            guard leaseFirst==ordinal,leaseBeganUS>=prior.publishedUS,
                  firstOrdinal==prior.firstOrdinal || firstOrdinal==ordinal else {return nil}
        } else if leaseFirst != prior.leaseFirst || leaseBeganUS != prior.leaseBeganUS {return nil}
        return armedUS-prior.observedUS
    }
}

/// The incoming cursor can belong to a rolling capture lasting minutes or
/// hours. Only admit a cursor above the REF limit for the very next ordinal
/// and the final, verified rolling DMA window on this module.
struct LiveRefRollingStop:Codable,Sendable,Equatable {
    static let refLimit=UInt64(PXIeLiveRefStrideLimit)*UInt64(PXIeCrossStride)
    let epoch,ordinal:Int
    let method,stop:UInt64
    let frames:UInt32

    static func preceding(_ p:[String:Int],version:Int)->Self? {
        guard let raw=p["RollingStop"],raw>=0,UInt64(raw)>=refLimit,
              let epoch=p["RollingRound"],(1...65535).contains(epoch),
              (p["LiveRefEpoch"] ?? 0)<epoch,
              SD200Target.nextRollingRound(p,version:version)==epoch+1,
              let method=UInt64(exactly:p["RollingMethod"] ?? -1),
              let frames=UInt32(exactly:p["RollingFrames"] ?? -1),
              let prior=UInt32(exactly:p["LiveRefOrdinal"] ?? 0) else {return nil}
        return Self(epoch:epoch,ordinal:Int(prior)+1,method:method,stop:UInt64(raw),frames:frames)
    }
    func matches(_ raw:UInt64,ordinal:Int)->Bool {
        var last=PXIeRollingPath()
        return self.ordinal==ordinal && (1...65535).contains(epoch) && raw==stop && raw>=Self.refLimit &&
            frames>0 && frames<=PXIeRollingMaxFrames &&
            PXIeRollingDivisor(method) != 0 &&
            PXIeRollingBoundary(method,frames)==1 && PXIeRollingAt(method,frames-1,&last)==1 &&
            PXIeRollingWithin(&last,raw)==1
    }
}

/// Calibration is taken from the bound card and checked once per session.
/// The receiver returns a new, read-only CPU copy for each accepted ordinal.
struct LiveRefDecoder {
    let settings:LiveRefSettings
    let rolling:LiveRefRollingStop?
    let scales:[CenteredLevels.Scale]
    let tdc:ClosedRange<Int>
    let commands,waitUS,lowDAC,highDAC,entryCommands,entryWaitUS:Int
    let activeMV,rearmMV:Double
    private(set) var dcModelMV:Double?
    let tableSHA256:String
    init(_ settings:LiveRefSettings,front:StreamFrontPlan) throws {
        try self.init(settings,profile:front.qualified(),binding:front.binding)
    }
    init(_ settings:LiveRefSettings,profile p:TomicProfile,binding:UInt64,rolling:LiveRefRollingStop?=nil) throws {
        self.rolling=rolling
        guard binding==settings.id.serviceID,
              p.registryID=="0x"+String(settings.id.registryID,radix:16),
              p.testPresetField==settings.io.frontPreset?.field,let t=p.tdc,
              t.lowerBound>=60,t.upperBound<=200,t.lowerBound<t.upperBound,
              let choice=settings.choice,let trigger=p.sensePlan(key:choice.key,receiver:true),
              trigger.lowV.isFinite,trigger.highV.isFinite,trigger.lowV<trigger.highV else {throw LiveRefFrame.invalid}
        if settings.hysteresis != .automatic {
            guard let base=p.sensePlan(key:choice.key & ~0xc00,receiver:true),
                  (choice.rising ? base.highDAC==trigger.highDAC:base.lowDAC==trigger.lowDAC),
                  base.offsetDAC==trigger.offsetDAC,
                  (trigger.highV-trigger.lowV > base.highV-base.lowV) == (settings.hysteresis != .narrow),
                  trigger.highV-trigger.lowV != base.highV-base.lowV
            else {throw LiveRefFrame.invalid}
        }
        tableSHA256=p.sha256
        guard let position=TomicPosition(0,0,loadMask:settings.loadMask) else {throw LiveRefFrame.invalid}
        let budget=try SenseReport.budget(p,position:position)
        let centers=UInt64(budget.centers[0])|(UInt64(budget.centers[1])<<16)
        var scales=try CenteredLevels.conversion(p,position,centers)
        if let one=settings.io.oneChannel {
            guard scales.count==2,
                  let scale=p.oneChannelScale(input:one.input,offsetDAC:scales[one.input].offsetDAC,loaded:position.loadMask & (1<<one.input) != 0)
            else {throw LiveRefFrame.invalid}
            let dac=scales[one.input].offsetDAC
            scales[one.input] = .init(input:one.input,columns:OneChannel.order,offsetDAC:dac,
                                     mvPerCode:scale.mvPerCode,zeroMV:scale.zeroMV)
        }
        self.scales=scales
        guard scales.count==2,scales[choice.input].offsetDAC==trigger.offsetDAC else {throw LiveRefFrame.invalid}
        self.settings=settings
        commands=budget.commands
        waitUS=budget.waitUS
        let io=settings.io
        entryCommands=13+(budget.commands-21)/2+(io.source == .trig ? 4:io.digital ? -6:0)
        var entry=21500+(io.source == .trig ? 40650:io.digital ? -1000:0)
        for input in 0...1 {
            guard let cap=position.compensation(p,input:input) else {throw LiveRefFrame.invalid}
            let change=(budget.centers[input]==32768 ? 0:30000)+(cap.code==0 ? 0:10000)
            entry+=Int(pxieTomicHeldWait(1000,0,0,UInt32(input),UInt32(change),0))
        }
        entryWaitUS=entry
        if io.frontKey != 0 {
            guard let route=p.liveIO(code:io.frontKey,key:choice.key) else {throw LiveRefFrame.invalid}
            if let slot=io.dcSlot {
                guard slot==route.dcSlot,(1...5).contains(slot),route.dcModel.isFinite,
                      abs(1000*route.dcModel-62.5*(Double(slot)-3))<2 else {throw LiveRefFrame.invalid}
                dcModelMV=1000*route.dcModel
            }
            lowDAC=Int(route.low)
            highDAC=Int(route.high)
            activeMV=route.tripModel*1000
            rearmMV=route.resetModel*1000
        } else {
            lowDAC=Int(trigger.lowDAC)
            highDAC=Int(trigger.highDAC)
            activeMV=(choice.rising ? trigger.highV:trigger.lowV)*1000
            rearmMV=(choice.rising ? trigger.lowV:trigger.highV)*1000
        }
        tdc=t
    }

    /// Exactly one START and one STOP enclose these three independent tags.
    /// Decode by identity without reordering the archived receipt.
    static func segment(_ words:ArraySlice<UInt64>,digital:Bool=false)->TimedSegment? {
        if digital {
            guard words.count==5,words.last==0,words.prefix(4).map({$0>>61})==[2,3,7,4] else {return nil}
            return TimedSegment.decode(Array(words.prefix(4)),routed:true,records:1)?.first
        }
        guard words.count==5,let first=words.first,first>>61==2,let end=words.last,end>>61==4 else {return nil}
        let triplet=words.dropFirst().dropLast()
        guard let ref=triplet.first(where:{$0>>61==3}),let sync=triplet.first(where:{$0>>61==7}),
              let tdc=triplet.first(where:{$0>>61==5}) else {return nil}
        return TimedSegment.decode([first,ref,sync,tdc,end],records:1)?.first
    }

    static func reads(_ middle:Int,groups:Int) -> Int {
        let span=2*PXIeCrossStride
        func parts(_ at:Int,_ size:Int)->Int {at%span+size>span ? 2:1}
        let start=(middle-groups/2)/16*128
        let size=groups==PXIeLiveRefTile ? PXIeStreamWindowBytes:groups*8+PXIeStreamOverlap
        return parts((middle/16*16-PXIeLiveRefTile/2)*8,PXIeWaveBytes)+parts(start,size)
    }

    // Recompute the entire compact slot from timestamps and the locked
    // request. Validate both full physical reads, including any discarded
    // flanks on either side of the DRAM wrap, before exposing ADC data.
    private func compactTiming(_ segment:TimedSegment,prior:UInt64,reads:Int) throws -> AnalogTiming {
        let bad=LiveRefFrame.invalid
        let lead=settings.leadTicks,trail=settings.trailTicks
        let limit=settings.hold ? PXIeLiveRefHoldUS:settings.deadline.us
        guard settings.quarter>0,
              let start=UInt64(segment.start),let ref=UInt64(segment.reference),ref>start,start>0,
              ref<1<<61,segment.sync==segment.reference,
              prior==0 || (start>prior && start-prior>=UInt64(PXIeCrossPostTicks)),
              ref-start>=UInt64(lead),ref-start<=UInt64(limit)*157+512,
              let stop=Int(segment.stopCount),tdc.lowerBound>=60,tdc.upperBound<=200
        else {throw bad}
        let timing:AnalogTiming
        if settings.io.coarse {
            guard segment.tdc==nil,let t=AnalogTiming(digitalStart:start,reference:ref,divisor:settings.io.divider) else {throw bad}
            timing=t
        } else {
            guard let fine=segment.tdc.flatMap({UInt64($0)}),
                let t=AnalogTiming(start:start,reference:ref,fine:fine,bounds:tdc,divisor:settings.io.divider,triggered:true) else {throw bad}
            timing=t
        }
        let required=(Int(ref-start)+trail)/settings.io.divider
        let first=timing.referenceGroup-lead*8/settings.io.divider
        guard first>=0,(required...required+8).contains(stop) else {throw bad}
        let visible=timing.referenceGroup-settings.visibleBefore/2
        let base=visible/16*128,span=PXIeCrossStride*2/settings.segments,length=settings.transferGroups*8
        let witness=base+settings.witnessGroups*8
        let floor=first*8,end=floor+3*length,written=stop*64
        func parts(_ offset:Int,_ bytes:Int) throws ->Int {
            guard offset%128==0,offset>=floor,offset+bytes<=end,
                  offset+bytes<=written,written-offset<=span else {throw bad}
            let boundary=(offset/span+1)*span
            if offset+bytes<=boundary {return 1}
            guard boundary-bytes>=floor,boundary+bytes<=end,
                  written-(boundary-bytes)<=span,boundary+bytes<=written else {throw bad}
            return 2
        }
        guard witness>=base,witness+PXIeWaveBytes<=base+length,
              visible*8+settings.points*4<=base+length,
              try parts(base,length)+parts(witness,PXIeWaveBytes)==reads else {throw bad}
        return timing
    }

    private func pair(_ v:[UInt64],prior:UInt64,done:Int) throws -> (LiveRefPair,AnalogTiming) {
        let bad=LiveRefFrame.invalid
        var stamps=Array(v[16...20])+Array(v[32...36])
        if stamps[4]>>61==2 && stamps[5]>>61==4 {stamps.swapAt(4,5)}
        let readsA=Int(v[37]&0xffffffff),readsB=Int(v[37]>>32)
        guard readsA+readsB==Int(v[3]>>32),
              let a=Self.segment(stamps[0...4],digital:settings.io.coarse),
              let b=Self.segment(stamps[5...9],digital:settings.io.coarse),
              let start=UInt64(a.start),let stop=UInt64(a.stopCount),let second=UInt64(b.start)
        else {throw bad}
        let t=try compactTiming(a,prior:prior,reads:readsA)
        let u=try compactTiming(b,prior:0,reads:readsB)
        guard u.referenceTicks==v[15],second>t.referenceTicks,
              settings.holdoff.matches([t.referenceTicks,u.referenceTicks],deadline:.long),
              stop>0,second-start>=(stop-1)*UInt64(settings.io.divider)+1,second-t.referenceTicks>=UInt64(settings.trailTicks),
              u.referenceTicks-start+UInt64(settings.trailTicks)<=UInt64(done)*157+512,
              v[21]<=(t.referenceTicks-start)*64,v[38]<=(u.referenceTicks-second)*64,
              let interval=u.interval(since:t) else {throw bad}
        return (LiveRefPair(timing:t,restartTicks:second-t.referenceTicks,
                            idleTicks:second-start-((stop-1)*UInt64(settings.io.divider)+1),spacingNS:interval.nominalNS),u)
    }

    func decode(_ reply:[UInt64],_ page:Data,ordinal:Int,prior:UInt64,stopRequested:Bool=false,
                cycle:LiveRefCycle?=nil) throws -> LiveRefFrame {
        try validated(reply,page,ordinal:ordinal,prior:prior,stopRequested:stopRequested,cycle:cycle,resident:false)
    }

    // The sealed record contains timing and calibration proof only. Raw
    // waveform pages are delivered separately, after the front has returned.
    func deepArm(_ reply:[UInt64],_ page:Data,ordinal:Int,prior:UInt64,stopRequested:Bool) throws -> LiveRefFrame {
        guard settings.isDeepArm else {throw LiveRefFrame.invalid}
        return try validated(reply,page,ordinal:ordinal,prior:prior,stopRequested:stopRequested,cycle:nil,resident:true)
    }
    private func validated(_ reply:[UInt64],_ page:Data,ordinal:Int,prior:UInt64,stopRequested:Bool,
                           cycle:LiveRefCycle?,resident:Bool) throws -> LiveRefFrame {
        let bad=LiveRefFrame.invalid,diagnostic=settings.diagnostic
        let words=resident ? 34:settings.headerWords,offset=words*8
        guard page.count>=offset,reply.count==16 else {throw bad}
        let v=FullAnalogAudit.words(page,0,words)
        func lo(_ i:Int)->Int {Int(v[i]&0xffffffff)}
        func hi(_ i:Int)->Int {Int(v[i]>>32)}
        func half(_ i:Int,_ j:Int)->Int {Int((v[i]>>(16*j))&65535)}
        let ticket=try settings.request(ordinal)
        let deadline=settings.deadline
        let hold=settings.hold
        let paced=resident && settings.deepPaced
        let post=resident ? settings.deepTailTicks:UInt64(settings.trailTicks)
        let tailUS=settings.io.divider==1 && !resident ? 0:Int((post*4+624)/625)
        // In v17 a first edge can still be followed by the entire second
        // segment before the next safe wait state. Round each side up.
        let reserve=settings.dual && settings.io.divider>1 ? 2*tailUS+(settings.leadTicks*4+624)/625:tailUS
        let spacing=hold && settings.batch && settings.dual ? settings.holdoff.us:0
        let armUS=resident ? settings.deepDeadlineUS:hold ? PXIeLiveRefHoldUS-reserve-(settings.io.bus == .listener ? PXIeLiveBusReserveUS:spacing):deadline.us
        let period=paced ? PXIeDeepPollUS:hold ? (settings.batch ? PXIeLiveRefSteadyUS:PXIeLiveRefPeriodUS):deadline.period
        let grace=resident ? settings.deepGraceUS:hold ? 20000+reserve+spacing:10000
        let quick=(hold && settings.batch) ? PXIeLiveRefQuickPolls:0
        // Slower polls of a divided deep record keep the same total.
        let maxPolls=paced ? PXIeLiveRefHoldUS/PXIeLiveRefSteadyUS+2+quick:
            hold ? (armUS+reserve+spacing)/period+2+quick:(diagnostic && !settings.batch ? 81:82)
        let cancelled=hold && v[21]==1
        let closedByPeer=hold && settings.io.bus == .source && v[21]==2
        let hit=lo(3)>0,done=lo(4),duration=hi(4),polls=lo(12),seen=hi(8)
        // State 13: the first record of the pair is complete and its holdoff runs.
        let waiting=spacing>0 ? 1<<13:0
        let first=resident || cycle?.firstOrdinal==ordinal
        let commandsBefore=settings.batch ? (first ? entryCommands:0):commands
        let io=settings.io
        let upper=io.digital ? 2:io.source == .trig ? 6:5
        let writesBefore=settings.batch ? (first ? 2*entryCommands+upper:0):2*commands+8
        let waitBefore=settings.batch ? (first ? entryWaitUS:0):waitUS
        let moves=(settings.traverse ? 3:2*settings.diagnosticSteps)+io.dcMoves
        let settled=diagnostic && settings.batch && !settings.dual && io.bandwidth != 20
        let armMoves=diagnostic ? (settings.batch && !settled ? moves-io.dcMoves:1):0
        guard settings.batch==(resident || cycle != nil) else {throw bad}
        if let cycle {
            let due=ordinal-cycle.leaseFirst+1>=PXIeLiveRefBatchLimit ||
                cycle.publishedUS-cycle.leaseBeganUS>=UInt64(PXIeLiveRefBatchUS)
            guard cycle.ordinal==ordinal,cycle.renewalOffered==(hold && due),
                  hold || cycle.leaseFirst==cycle.firstOrdinal,
                  cycle.observedUS-cycle.armedUS+UInt64(lo(28))==UInt64(done),
                  cycle.capturedUS-cycle.beganUS>=duration,
                  first ? cycle.leaseFirst==ordinal:true,
                  diagnostic ? (30000...40000).contains(cycle.diagnosticBiasUS):cycle.diagnosticBiasUS==0,
                  cycle.armedUS-cycle.beganUS>=UInt64(waitBefore+io.dcMoves*15000)+(settled ? UInt64(cycle.diagnosticBiasUS):0) else {throw bad}
        }
        guard v.prefix(16).elementsEqual(reply),
              lo(0)==(resident ? PXIeDeepSignature:PXIeLiveRefSignature),
              hi(0)==(resident ? PXIeDeepVersion:PXIeLiveRefVersion),
              v[1]==settings.id.registryID,v[2]==ticket,v[14]==prior,prior<(1<<61),
              lo(3)==(hit ? (resident ? settings.residentPoints/2:settings.points/2):0),
              page.count==offset+(resident ? 0:lo(3)*8*settings.segments),
              !resident || (hi(3)==0 && (hit || (v[32]==0 && v[33]==0))),
              half(5,0)==lowDAC,half(5,1)==highDAC,
              half(5,2)==scales[0].offsetDAC,half(5,3)==scales[1].offsetDAC,
              half(6,0)==tdc.lowerBound,half(6,1)==tdc.upperBound,
              hi(7)==1,lo(8)==0xc03,[2,0x3c076].contains(lo(9)),
              (io.bus == .listener ? [0x3c076,0x3c077].contains(hi(9)):hi(9)==(io.coarse ? 3:0x46)),
              lo(10)==0x3c076,hi(10)==io.baseClock,hi(11)==0,lo(23)==settings.io.divider,
              lo(26)==io.baseClock,hi(26)==io.clock,hi(28)==Int(io.key),
              lo(27)==commandsBefore+moves*3,hi(27)==writesBefore+moves*7,
              hi(31)==waitBefore+moves*30000,
              lo(28)>0,lo(28)<PXIeInputDefaultUS,(1...maxPolls).contains(polls),
              done>=lo(28)+period*(polls-1)-(period-PXIeLiveRefQuickUS)*min(quick,polls-1),
              // Wide single steps settle the first DAC move before ARM.
              duration>=hi(31)+done-armMoves*30000,
              duration<=PXIeStreamDeadlineUS+200000+(hold ? done:0),hi(30)==0,
              v[24]<LiveRefRollingStop.refLimit ||
                  (cycle?.firstOrdinal ?? ordinal)==ordinal && v[25]==0 && rolling?.matches(v[24],ordinal:ordinal)==true,
              [0,2,6].contains(hi(25)),lo(25)<=(hi(25)==0 ? 1:2),
              v[24]%8==0,(v[24]==0 || (v[24]>=64 && lo(25)<(hi(25)==0 ? 1:2))),
              hi(25) != 6 || (v[24] != 0 && lo(25)==0),
              !settings.batch || first || (hi(25) != 0)==settings.dual else {throw bad}
        // On a late STOP, the state-5 sample did not authorize DMA. The
        // frozen record count is still real, even when it equals the
        // whole request. Keep both counters, never infer a hit from them.
        let lateStop = !diagnostic && !resident && !hit && v[22] != 0
        if lateStop {
            guard v[21]==0 || cancelled || closedByPeer else {throw bad}
            let before=hi(22)&3,finished=lo(30),aperture=settings.leadTicks+settings.trailTicks
            let bound=UInt64(hold ? PXIeLiveRefStrideLimit*PXIeCrossStride:deadline.cursorBound)
            guard hi(22)==(Int(PXIeLiveRefStopTag)|before),lo(7)==5,done<=lo(22),lo(22)<=duration,
                  PXIeLiveRefLateStop(UInt32(settings.segments),UInt64(before),UInt64(finished),v[29],v[13],bound) != 0,
                  lo(22)*157+512>=aperture+(finished-1)*max(aperture,settings.holdoff.ticks)
            else {throw bad}
        }
        if diagnostic {
            let center=scales[settings.input].offsetDAC
            guard hit != settings.incompleteTest,v[21]>=64,v[21]<2*UInt64(PXIeCrossStride),v[21]%8==0,
                  lo(22)>(settled ? 0:Int(cycle?.diagnosticBiasUS ?? 0)),
                  lo(22)<(settings.batch && !settled ? 50000:9000),!settled || polls>=3,
                  lo(22)+30000<=done,
                  (8192...57344).contains(hi(22)),settings.rising ? hi(22)+500<center:center+500<hi(22) else {throw bad}
        } else if cancelled {
            // A tail that began inside the window can be stopped after it.
            guard !hit,stopRequested,done<armUS+(paced && lo(7)==6 ? grace:0),v[22]==0 || lateStop else {throw bad}
        } else if closedByPeer {
            guard !hit,(PXIeLiveBusMinimumUS..<armUS).contains(done),v[22]==0 || lateStop else {throw bad}
        } else if v[21] != 0 || (v[22] != 0 && !lateStop) || (settings.io.bus == .source && !hit) {throw bad}
        if settings.dual {
            if settings.diagnosticSteps==2 {
                guard v[38]>=64,v[38]%8==0,
                      (30000...40000).contains(hi(39)),lo(39)>lo(22)+30000+hi(39),
                      lo(39)<lo(22)+85000,lo(39)+30000<=done,
                      v[38]<=UInt64((lo(39)-lo(22))*157+512)*64 else {throw bad}
            } else if v[38] != 0 || v[39] != 0 {throw bad}
        }
        let time:AnalogTiming?
        var leading:LiveRefPair?
        if hit {
            guard done<armUS+(diagnostic ? 0:grace),
                  hi(6)==0x7fff,lo(7)==10,seen & ~(0x468|waiting)==0,seen&0x400 != 0,seen.nonzeroBitCount<=polls,
                  lo(11)==io.eventBytes*settings.segments,resident ? hi(12)==0:(1..<50000).contains(hi(12)),v[13]==0,hi(23)==4,v[29]==0,
                  lo(30)==settings.segments,(1..<50000).contains(lo(31)) else {throw bad}
            if settings.dual {
                (leading,time)=try pair(v,prior:prior,done:done)
            } else {
                guard let segment=Self.segment(v[16...20],digital:io.coarse) else {throw bad}
                let point:AnalogTiming
                if resident {
                    let fill=settings.deepFillTicks,d=UInt64(settings.io.divider)
                    let window=UInt64(paced ? armUS:PXIeLiveRefHoldUS)*157+512
                    guard let start=UInt64(segment.start),let ref=UInt64(segment.reference),
                          let stop=UInt64(segment.stopCount),let fine=segment.tdc.flatMap({UInt64($0)}),
                          start>0,ref>start,ref-start>=fill,ref-start<=window,
                          prior==0 || (start>prior && start-prior>=UInt64(PXIeCrossPostTicks)),
                          segment.sync==segment.reference,((ref-start+post)/d...(ref-start+post)/d+8).contains(stop),
                          let t=AnalogTiming(start:start,reference:ref,fine:fine,bounds:tdc,divisor:settings.io.divider,triggered:true),
                          v[32]==stop*64,v[33]==UInt64(t.referenceGroup),
                          abs(t.referenceGroup-Int(stop)*8+(settings.residentPoints-settings.residentBefore)/2)<=65 else {throw bad}
                    point=t
                } else if settings.quarter==0 {
                    let record=try FullAnalogRecord(segment,after:prior==0 ? nil:prior,tdc:tdc,depth:.one,deadline:deadline,heldReference:hold)
                    guard let t=record.timing,hi(3)==Self.reads(t.referenceGroup,groups:lo(3)) else {throw bad}
                    point=t
                } else {
                    point=try compactTiming(segment,prior:prior,reads:hi(3))
                }
                guard let start=UInt64(segment.start),point.referenceTicks==v[15],
                      v[15]-start+post<=UInt64(done)*(diagnostic && !settings.batch ? 200:157)+512,
                      v[21]<=(v[15]-start)*64 else {throw bad}
                time=point
            }
        } else {
            let bound=UInt64(hold ? PXIeLiveRefStrideLimit*PXIeCrossStride:deadline.cursorBound)
            guard hi(3)==0,cancelled || closedByPeer || (armUS..<(armUS+grace)).contains(done),
                  hi(6)==0x7d7f,
                  // STOP can also end the fill or the tail of a divided deep
                  // record. The final state is then the highest one seen.
                  paced && cancelled ? ([3,5,6].contains(lo(7)) && seen & ~0x68==0 && seen>>lo(7)==1):
                    (lo(7)==5 && seen & ~(settings.dual && lo(30)>0 ? 0x68|waiting:0x28)==0 && seen&32 != 0),
                  seen.nonzeroBitCount<=polls,lateStop || lo(30)<settings.segments,
                  !settings.incompleteTest || lo(30)==1,!settings.dual || v[32...39].allSatisfy({$0==0}),
                  lo(11)==0,hi(12)==0,v[15...20].allSatisfy({$0==0}),hi(23)==3,
                  lateStop || (v[29]>=64 && v[29]<bound && v[29]%8==0 &&
                    (v[13]==0 || (v[13]>=v[29] && v[13]<bound && v[13]%8==0))),
                  lo(31)==0 else {throw bad}
            time=nil
        }
        guard page.withUnsafeBytes({ (raw:UnsafeRawBufferPointer) in
            raw.bindMemory(to:UInt64.self).dropFirst(words).allSatisfy {$0&0x003f003f003f003f==0}
        }) else {throw bad}
        let split=page.count-(resident ? 0:lo(3)*8)
        if leading != nil {leading?.bytes=page.subdata(in:offset..<split)}
        let payload=page.subdata(in:split..<page.count)
        return LiveRefFrame(settings:settings,ordinal:ordinal,scales:scales,activeMV:activeMV,rearmMV:rearmMV,
                            timing:time,header:v,bytes:payload,cycle:cycle,pair:leading,segment:leading==nil ? 0:1,
                            tableSHA256:tableSHA256,dcModelMV:dcModelMV,
                            rolling:v[24]>=LiveRefRollingStop.refLimit ? rolling:nil)
    }
}

struct LiveRefPair: Sendable {
    let timing:AnalogTiming
    let restartTicks,idleTicks:UInt64
    let spacingNS:Double
    var bytes=Data()
}

struct LiveRefFrame: Sendable, Identifiable {
    static var invalid:ScopeError {ScopeError("Hardware trigger, timing, calibration or DMA receipt mismatch")}
    let settings:LiveRefSettings
    let ordinal:Int
    let scales:[CenteredLevels.Scale]
    let activeMV,rearmMV:Double
    let timing:AnalogTiming?
    let header:[UInt64]
    let bytes:Data
    var cycle:LiveRefCycle?=nil
    var transfer:LiveBusTransfer?=nil
    var pair:LiveRefPair?=nil
    var segment=0
    var tableSHA256:String?=nil
    var dcModelMV:Double?=nil
    var rolling:LiveRefRollingStop?=nil
    // One of many records of a single ARM. The number counts triggers.
    var event:RecordRing.Event?=nil
    var recordArm:RecordArm?=nil
    var quad:QuadCalibration?=nil
    /// The stored bytes always start and end on an eight-byte transfer.
    var firstPhase:Int {settings.io.oneChannel==nil ? 0:(deepWindow?.first ?? 0)&3}
    var columnOrder:[Int] {quad?.order ?? OneChannel.order}
    var fourCoreOrderMeasured:Bool {quad != nil}
    var internalQuadReference:Bool {
        settings.io.oneChannel != nil && settings.batch && header.count==PXIeLiveRefWords &&
            (header[23]==UInt64(PXIeQuadReferenceTag) || header[23]==UInt64(PXIeQuadLegacyTag))
    }
    var packedOrder:UInt32 {
        columnOrder.enumerated().reduce(0) {$0 | UInt32($1.element) << (2*$1.offset)}
    }
    // A short circular run may fall back to individual hardware arms.
    // Its display sequence continues, but the actual ARM ordinal, receipt
    // and optional DMA event always belong to the original producer.
    var continuedTrigger:Int?=nil
    var id:Int {continuedTrigger ?? event?.number ?? (settings.dual ? ordinal*2+segment:ordinal)}
    var label:String {(continuedTrigger ?? event?.number).map(String.init) ?? (settings.dual && hit ? "\(ordinal).\(segment+1)":"\(ordinal)")}
    var firstFrame:LiveRefFrame? {
        guard let pair,segment==1 else {return nil}
        return LiveRefFrame(settings:settings,ordinal:ordinal,scales:scales,activeMV:activeMV,rearmMV:rearmMV,
                            timing:pair.timing,header:header,bytes:pair.bytes,cycle:cycle,transfer:transfer,pair:pair,tableSHA256:tableSHA256)
    }
    var hit:Bool {timing != nil}
    var stoppedInWait:Bool {
        !hit && !settings.diagnostic && settings.hold && header.count>=32 &&
            header[6]>>32==0x7d7f && header[7]==0x100000005 && header[11]==0 && header[23]>>32==3
    }
    var discardedAtStop:Int {!hit && !settings.diagnostic && header[22] != 0 ? Int(header[30]&0xffffffff):0}
    var partial:Bool {!hit && settings.dual && UInt32(truncatingIfNeeded:header[30])==1}
    var cancelled:Bool {settings.hold && header[21]==1}
    var reference:UInt64 {timing?.referenceTicks ?? 0}
    var lastReference:UInt64 {hit ? header[15]:header[14]}
    func follows(_ prior:LiveRefFrame)->Bool {
        guard !prior.cancelled,settings==prior.settings,prior.ordinal+1==ordinal,
              prior.lastReference==header[14],(header[25]>>32 != 0)==prior.settings.dual else {return false}
        let raw=header[24],count=UInt32(truncatingIfNeeded:header[25])
        if header[25]>>32==6 {
            return prior.partial && raw != 0 && raw==prior.header[13] && count==0
        }
        return (raw==0 && count==0) ||
            (raw==prior.header[13] && count==UInt32(truncatingIfNeeded:prior.header[30]))
    }
    var waitUS:Int {Int(header[4]&0xffffffff)}
    var elapsedUS:Int {Int(header[4]>>32)}
    var transfers:Int {Int(header[3]>>32)}
    // Samples of one input. The other input has none in one-channel mode.
    var points:Int {
        if deepWindow != nil,settings.io.oneChannel != nil {return settings.samples}
        return bytes.count/4*settings.density
    }
    var inputs:[Int] {settings.inputs}
    // ActiveMV and rearmMV always remain the two raw table predictions.
    var estimatedTripMV:Double {activeMV+(settings.correction?.bias(settings.steps) ?? 0)}
    // A deep-record detail window can be anywhere in the stopped ring.
    // Its hardware zero remains fixed even when outside the visible slice.
    var deepWindow:(first:Int,zero:Double)?=nil
    var deepZero:Double? {deepWindow?.zero}
    // Full slots have a measured, line-aligned start. Keep their exact
    // trigger coordinate even on a replay or when a newer slot arrives.
    var slotZero:Double?=nil
    var slotIdentity:UUID?=nil
    // The TDC fraction identifies a position inside a transfer group.
    // Four-core mode doubles the number of samples in that group.
    var zero:Double {
        deepZero ?? slotZero ?? (Double(settings.visibleBefore)+2*(timing?.groupFraction ?? 0))*Double(settings.density)
    }
    // A linear estimate at the hardware timestamp. Never translate the
    // trace to force agreement with the nominal comparator setting.
    var measuredAtRef:Double? {
        guard hit,settings.io.localComparator || settings.io.oneChannel?.input==settings.input else {return nil}
        let i=Int(zero)
        guard i>=0,i+1<points else {return nil}
        let a=value(i,input:settings.input)
        return a+(value(i+1,input:settings.input)-a)*(zero-Double(i))
    }
    func timeNS(_ index:Int)->Double {(Double(index)-zero)*settings.io.sampleNS}
    func value(_ index:Int,input:Int) -> Double {
        guard inputs.contains(input),(0..<points).contains(index) else {return .nan}
        let offset=offset(index,input)
        let word=bytes.withUnsafeBytes {$0.loadUnaligned(fromByteOffset:offset,as:Int16.self)}
        return Double(Int16(littleEndian:word)>>6)*scales[input].mvPerCode+scales[input].zeroMV
    }

    private func offset(_ i:Int,_ input:Int)->Int {
        if settings.io.oneChannel != nil {
            let n=i+firstPhase
            return n/4*8+columnOrder[n%4]*2
        }
        return 8*(i/2)+(settings.io.divider==1 ? 4*input+2*(i%2):2*input+4*(i%2))
    }

    /// Full-rate DMA orders words 01 / 23. Rolling and FIFO have different layouts.
    func millivolts(_ input:Int) -> [Double] {
        guard inputs.contains(input),hit else {return []}
        let scale=scales[input]
        return bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            var values=[Double]()
            values.reserveCapacity(points)
            for i in 0..<points {
                let word=Int16(littleEndian:raw.loadUnaligned(fromByteOffset:offset(i,input),as:Int16.self))
                values.append(Double(word>>6)*scale.mvPerCode+scale.zeroMV)
            }
            return values
        }
    }
    func verified(_ p:[String:Int],epoch:Int) -> Bool {
        guard event==nil,!settings.grouped else {return false}
        // Each arm uses an isolated timestamp pool. On the first hit the
        // witness and full transfer get separate empty buffer sets too.
        let resident=header.count==34 && header[0]&0xffffffff==UInt64(PXIeDeepSignature)
        let arms=resident ? 1:(cycle.map {ordinal-$0.leaseFirst+1} ?? 0)
        guard settings.io.divider==1 || p["LiveRefDivisor"]==settings.io.divider,
              p["LiveRefPoolArms"]==arms,let reads=p["LiveRefPoolReads"],
              (0...4*settings.segments*arms).contains(reads),reads==0 || reads>=2*settings.segments,arms==0 || reads>=transfers,
              p["LiveRefPoolReuse"]==max(0,arms-1)+max(0,reads-2) else {return false}
        guard let waits=p["LiveRefSeekWaits"],let confirms=p["LiveRefConfirmWaits"],
              (0...transfers).contains(waits),(0...waits).contains(confirms),
              p["LiveRefLastRead"]==0,p["LiveRefLastAt"]==0,
              let discarded=p["LiveRefDiscarded"],confirms==0 ? discarded==0 : [0x13,0x93,0xd3].contains(discarded)
        else {return false}
        if hit && !resident {
            guard let polls=p["LiveRefSeekPolls"],(1...256).contains(polls),
                  let master=p["LiveRefLastMasterUS"],(1...Int(header[12]>>32)).contains(master),
                  let first=p["LiveRefFirstSeek"],let last=p["LiveRefSeekStatus"],
                  [0x13,0x93,0xd3].contains(first),[0x13,0x93,0xd3].contains(last) else {return false}
        } else if p["LiveRefSeekPolls"] != 0 || p["LiveRefLastMasterUS"] != 0 {return false}
        let stamps=Array(header[16...20])+(settings.dual ? Array(header[32...36]):[])
        let order=hit ? stamps.filter{$0 != 0}.reduce(0) {$0*10+Int($1>>61)} : 0
        if settings.io.bandwidth != 20 || p["LiveBandProtocol"] != nil {
            guard p["LiveBandProtocol"]==1,p["LiveRefBand"]==settings.io.bandwidth,
                  p["LiveRefIO"]==Int(settings.io.key),settings.matchesFront(p)
            else {return false}
        }
        if settings.io.key != 0 {
            guard p["LiveRefIO"]==Int(settings.io.key),p["LiveRefPinsReleased"]==1,
                  p["LiveRefInputActive"]==Int(header[9]>>32),p["LiveRefInputAfter"]==0x3c076,
                  p["LiveRefClockActive"]==settings.io.clock,p["LiveRefClockAfter"]==settings.io.baseClock else {return false}
        }
        if let q=settings.io.clockInput,!q.verifiedCapture(p) {return false}
        if let one=settings.io.oneChannel,!one.verifiedCapture(p,settings.io.key) {return false}
        let cleared=header[25]>>32==6
        if let rolling {
            guard rolling.epoch==epoch,rolling.matches(header[24],ordinal:ordinal),header[25]==0,
                  p["RollingStop"]==Int(rolling.stop),p["RollingFrames"]==Int(rolling.frames),
                  p["RollingMethod"]==Int(rolling.method),p["LiveRefPriorRaw"]==Int(rolling.stop),
                  p["LiveRefPriorRecords"]==0 else {return false}
        }
        guard p["LiveRefInitialRaw"]==Int(header[24]),
              p["LiveRefInitialRecords"]==Int(header[25]&0xffffffff),
              p["LiveRefClearedRecord"]==(cleared ? 1:0),
              !cleared || (p["LiveRefPriorRaw"]==Int(header[24]) && p["LiveRefPriorRecords"]==1)
        else {return false}
        guard p["LiveRefSlots"]==settings.segments,p["LiveRefPartial"]==(partial ? 1:0),
              p["LiveRefHoldoffTicks"]==settings.holdoff.ticks,
              p["LiveRefStepCount"]==(settings.diagnosticSteps==2 ? 1:0),
              p["LiveRefSecondTestUS"]==(settings.dual ? Int(header[39]&0xffffffff):0),
              p["LiveRefSecondBiasUS"]==(settings.dual ? Int(header[39]>>32):0),
              p["LiveRefSecondProgress"]==(settings.dual ? Int(header[38]):0) else {return false}
        return p["LiveRefProtocol"]==PXIeLiveRefVersion && p["LiveRefEpoch"]==epoch &&
        p["LiveRefPosition"]==settings.quarter*25 && (p["LiveRefPermille"] ?? 0)==settings.permille &&
        p["LiveRefPreTicks"]==(resident ? Int(settings.deepFillTicks):settings.leadTicks) &&
        p["LiveRefPostTicks"]==(resident ? Int(settings.deepTailTicks):settings.trailTicks) &&
        p["LiveRefInFlight"]==0 && p["LiveRefFrontReleased"]==1 &&
        p["LiveRefBatch"]==(settings.batch ? 1:0) && p["LiveRefAbandoned"]==0 &&
        p["LiveRefBatchFirst"]==(cycle?.firstOrdinal ?? ordinal) &&
        p["LiveRefLeaseFirst"]==(cycle?.leaseFirst ?? ordinal) &&
        p["LiveRefVerifiedThrough"]==ordinal &&
        p["LiveRefOrder"]==order && p["LiveRefWindow"]==settings.deadline.rawValue &&
        p["LiveRefIndex"]==0 && p["LiveRefPlan"]==0 &&
        p["LiveRefEventOK"]==(hit ? 1:0) && p["LiveRefRecordOK"]==(hit ? 1:0) &&
        p["LiveRefSlotOK"]==(hit ? 1:0) && p["LiveRefRecords"]==Int(header[30]&0xffffffff) &&
        p["LiveRefReady"]==1 && p["LiveRefOrdinal"]==ordinal &&
        p["LiveRefKey"]==Int(header[2]&0xffff) && p["LiveRefTest"]==(settings.diagnostic ? 1:0) &&
        p["LiveRefHold"]==(settings.hold ? 1:0) && p["LiveRefCancelled"]==(cancelled ? 1:0) &&
        p["LiveRefState"]==(hit ? 10:resident && settings.deepPaced && cancelled ? Int(header[7]&0xffffffff):5) && p["LiveRefReference"]==Int(lastReference) &&
        p["LiveRefElapsed"]==waitUS && p["LiveRefTransfers"]==transfers &&
        p["LiveRefTimestampBytes"]==(hit ? settings.io.eventBytes*settings.segments:0) && p["LiveRefStage"]==8 &&
        p["LiveRefFailure"]==0 && p["LiveRefRetained"]==0 && p["LiveRefRestored"]==1 &&
        p["PCICommand"]==0 && (p["RollingRound"] ?? 0)==epoch
    }
}

/// The FPGA records one edge or a pair per arm. Longer finite buffers
/// consist of complete pairs separated by readout and rearming.
struct TriggerBufferPlan:Equatable,Sendable {
    let depth:InputDepth
    var count:Int {depth.rawValue}
    var paired:Bool {count>1}
    func needsNext(hits:Int,hit:Bool,cancelled:Bool)->Bool {
        hit && !cancelled && hits>0 && hits<count && hits%2==0
    }
}

/// Received records in arrival order, up to a fixed count. The storage is
/// split into parts: while the display holds a snapshot, the next append
/// copies one part and not the whole list.
struct LiveRefRecords:RandomAccessCollection,Sendable {
    static let part=64
    let capacity:Int
    private var parts=[[LiveRefFrame?]]()
    private var skip=0
    private(set) var count=0
    init(capacity:Int) {
        precondition(capacity>0)
        self.capacity=capacity
    }
    var startIndex:Int {0}
    var endIndex:Int {count}
    subscript(_ i:Int)->LiveRefFrame {
        precondition(i>=0 && i<count)
        return parts[(skip+i)/Self.part][(skip+i)%Self.part]!
    }
    /// The oldest record leaves once the list is full.
    mutating func append(_ frame:LiveRefFrame) {
        if parts.last.map({$0.count==Self.part}) ?? true {
            var next=[LiveRefFrame?]()
            next.reserveCapacity(Self.part)
            parts.append(next)
        }
        parts[parts.count-1].append(frame)
        guard count==capacity else {count+=1;return}
        // Do not pin up to 63 retired records (up to 2 GiB EACH)
        // until the next part boundary. Other snapshots keep their copy.
        parts[0][skip]=nil
        skip+=1
        if skip==Self.part {parts.removeFirst();skip=0}
    }
    mutating func append(contentsOf frames:[LiveRefFrame]) {
        for frame in frames.suffix(capacity) {append(frame)}
    }
}

/// Keep complete events. An idle wait updates counters only. The producer
/// and the display exchange bounded snapshots, never a view onto a DMA page.
struct LiveRefHistory:Sendable {
    /// Two cards that share a trigger keep fewer records.
    static let paired=32
    var capacity:Int {frames.capacity}
    private(set) var frames:LiveRefRecords
    /// What happens at `capacity`. The host only shows this policy.
    let policy:RecordRing.Policy
    init(capacity:Int=Self.paired,policy:RecordRing.Policy = .circular) {
        frames=LiveRefRecords(capacity:capacity)
        self.policy=policy
    }
    /// Records from a file, in the order in which they arrived.
    init(saved:[LiveRefFrame],counters:RecordRing.Counters?) throws {
        guard let last=saved.last,saved.allSatisfy({$0.hit && $0.settings==last.settings}),
              zip(saved,saved.dropFirst()).allSatisfy({$0.id<$1.id && $0.reference<$1.reference}) else {throw LiveRefFrame.invalid}
        self.init(capacity:saved.count,policy:.fill)
        frames.append(contentsOf:saved)
        latest=last
        hits=saved.count
        attempts=counters?.arms ?? saved.count/last.settings.segments
        stream=counters
    }
    /// Every requested record is here, and nothing was replaced.
    var full:Bool {policy == .fill && hits>=capacity}
    private(set) var latest:LiveRefFrame?
    private(set) var hits=0
    private(set) var partials=0
    private(set) var discardedAtStop=0
    private(set) var waits=0
    private(set) var attempts=0
    private(set) var seconds=0.0
    private(set) var waitingSeconds=0.0
    private(set) var lastGapUS:UInt64?
    // Counts cover the whole session. Only the FPGA-rearmed portion
    // provides armedUS and gapUS, so never extrapolate its duty cycle.
    private(set) var stream:RecordRing.Counters?
    private(set) var softwareRearm:String?
    var discarded:Int {stream?.discarded ?? discardedAtStop}
    var waitingRatio:Double? {
        if softwareRearm != nil {return nil}
        if let stream {return stream.armedRatio}
        guard seconds>0,waitingSeconds<=seconds else {return nil}
        return waitingSeconds/seconds
    }

    /// A change of rearm method is not a new acquisition. Keep the
    /// verified records, the sequence gaps and the original time origin.
    mutating func append(_ update:RecordRing.Update,seconds:Double) throws {
        switch update {
        case .records(let records,let counters):
            try append(records,counters,seconds:seconds)
        case .frame(let frame):
            try append(frame,seconds:seconds)
        case .softwareRearm(let reason):
            guard seconds.isFinite,seconds>=self.seconds,softwareRearm==nil,
                  let totals=stream,totals.received==hits,totals.triggers>=(frames.last?.id ?? 0),
                  policy == .circular || hits==0,latest?.settings.paged != true else {throw LiveRefFrame.invalid}
            softwareRearm=reason
            self.seconds=seconds
        }
    }

    mutating func append(_ incoming:LiveRefFrame,seconds:Double,discardUnpaired:Bool=false) throws {
        var frame=incoming
        guard seconds.isFinite,seconds>=self.seconds,!frame.settings.diagnostic,
              frame.continuedTrigger==nil else {throw LiveRefFrame.invalid}
        if let last=latest {
            guard !last.cancelled,last.settings==frame.settings else {throw LiveRefFrame.invalid}
            if last.event != nil {
                // A failed hardware run may have consumed ordinals and
                // seen REFs beyond the last record it could transfer.
                guard softwareRearm != nil,last.ordinal<frame.ordinal,last.reference<=frame.header[14],
                      last.scales==frame.scales,last.tableSHA256==frame.tableSHA256,
                      last.activeMV==frame.activeMV,last.rearmMV==frame.rearmMV else {throw LiveRefFrame.invalid}
            } else {
                guard last.ordinal+1==frame.ordinal,last.lastReference==frame.header[14] else {throw LiveRefFrame.invalid}
                if let current=frame.cycle {
                    guard let old=last.cycle,let gap=current.gap(after:old) else {throw LiveRefFrame.invalid}
                    lastGapUS=gap
                }
            }
        }
        if var totals=stream {
            guard softwareRearm != nil,!discardUnpaired,frame.event==nil,!frame.settings.paged,
                  !frame.settings.dual,frame.firstFrame==nil,RecordRing.supports(frame.settings),
                  !frame.hit || frame.reference>frame.header[14] else {throw LiveRefFrame.invalid}
            totals.arms+=1
            totals.triggers+=frame.hit ? 1:frame.discardedAtStop
            totals.discarded+=frame.discardedAtStop
            if frame.hit {
                totals.received+=1
                frame.continuedTrigger=totals.triggers
            }
            stream=totals
        }
        if discardUnpaired {
            discardedAtStop+=Int(frame.header[30]&0xffffffff)
        } else if frame.hit {
            guard frame.settings.dual==(frame.firstFrame != nil) else {throw LiveRefFrame.invalid}
            if let first=frame.firstFrame {frames.append(first)}
            frames.append(frame)
            hits+=frame.settings.segments
        } else if frame.discardedAtStop>0 {discardedAtStop+=frame.discardedAtStop}
        else if frame.partial {partials+=1}
        else if !frame.cancelled {waits+=1}
        latest=frame
        attempts+=1
        waitingSeconds+=Double(frame.waitUS-Int(frame.header[28]&0xffffffff))*1e-6
        self.seconds=seconds
    }

    /// Records of a hardware-rearmed session. Trigger numbers may skip
    /// records that were overwritten on the card, but never repeat.
    mutating func appendGroup(_ member:RecordGroupUpdate.Member,partial:Bool,seconds:Double)throws {
        guard member.frames.isEmpty || (member.frames.count==member.frames[0].settings.segments &&
            capacity%member.frames.count==0 && (policy == .circular || hits+member.frames.count<=capacity))
        else {throw RecordRing.invalid}
        try append(member.frames,member.counters,seconds:seconds)
        if partial {partials+=1}
        discardedAtStop=member.counters.discarded
    }
    mutating func append(_ records:[LiveRefFrame],_ counters:RecordRing.Counters,seconds:Double) throws {
        guard seconds.isFinite,seconds>=self.seconds,softwareRearm==nil,latest==nil || stream != nil else {throw LiveRefFrame.invalid}
        for frame in records {
            guard frame.hit,let event=frame.event,latest.map({
                $0.settings==frame.settings && $0.reference<frame.reference && ($0.event?.number ?? .max)<event.number
            }) ?? true else {throw LiveRefFrame.invalid}
            latest=frame
        }
        hits+=records.count
        attempts=max(attempts,counters.arms)
        frames.append(contentsOf:records)
        stream=counters
        self.seconds=seconds
    }
}
