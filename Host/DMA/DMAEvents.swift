import Foundation

/// Selects a preset for the interval between successive hardware references.
/// Counts are in the same 6.4 ns units as the coarse reference timestamps.
enum InputHoldoff:Int,CaseIterable {
    case off,us2500,us5000,us10000,us20000
    var us:Int {self == .off ? 0:2500<<(rawValue-1)}
    var ticks:Int {us*625/4}
    var suffix:[String] {self == .off ? []:["hold"+String(us)+"us"]}
    var prefix:UInt64 {UInt64(rawValue)<<36}
    func available(_ version:Int)->Bool {
        self == .off || (version>=167 && version<=PXIeStampAPI-0x51600000+5)
    }
    func sharedAvailable(_ version:Int)->Bool {
        self == .off || (version>=178 && available(version))
    }
    func jointMarker(_ base:Int)->Int {base | (rawValue<<16)}
    init?(jointWord word:UInt64) {
        guard let code=Self(rawValue:Int((word>>48)&15)),
              code.sharedAvailable(Int(word&0xffff_ffff)-0x51600000+5) else {return nil}
        self=code
    }
    func acceptsReceiver(_ first:UInt64,_ second:UInt64)->Bool {
        // The two time bases may differ by one tick across the event pair.
        second>first && second-first>=UInt64(max(0,ticks-1))
    }
    func fits(_ depth:InputDepth,deadline:InputDeadline = .standard,version:Int=PXIeStampAPI-0x51600000+5)->Bool {
        guard self != .off else {return true}
        guard depth != .one,available(version),deadline.available(version) else {return false}
        let extended=deadline != .standard && version>=PXIeInputLongHoldAPI-0x51600000+5
        guard depth != .sixteen || extended else {return false}
        let budget=extended ? deadline.us:PXIeInputDefaultUS
        return PXIeCrossPreTicks+PXIeCrossPostTicks+(depth.rawValue-1)*ticks<budget*625/4
    }
    func matches(_ references:[UInt64],deadline:InputDeadline = .standard)->Bool {
        guard let depth=InputDepth(rawValue:references.count),fits(depth,deadline:deadline) else {return false}
        for (a,b) in zip(references,references.dropFirst()) where b<=a || b-a<UInt64(ticks) {
            return false
        }
        return true
    }
}

/// Single-arm observation limits. One hardware acquisition with up
/// to 81 polls. Intervals use the host timer, never the sample clock.
enum InputDeadline:Int,CaseIterable {
    case standard,medium,long
    var us:Int {switch self {
        case .standard:return PXIeInputDefaultUS
        case .medium:return PXIeInputMediumUS
        case .long:return PXIeInputLongUS
    }}
    var period:Int {us/80}
    var expiry:Range<Int> {us..<(us+10000)}
    var cursorBound:Int {
        switch self {
        case .standard:return 2*PXIeCrossStride
        case .medium:return 5*PXIeCrossStride
        case .long:return 9*PXIeCrossStride
        }
    }
    var suffix:[String] {self == .standard ? []:["wait"+String(us/1000)+"ms"]}
    var prefix:UInt64 {self == .standard ? 0:UInt64(PXIeInputWindowBase+rawValue)<<48}
    func available(_ version:Int)->Bool {
        self == .standard || (version>=PXIeInputWindowAPI-0x51600000+5 && version<=PXIeStampAPI-0x51600000+5)
    }
    var jointExtra:Int {rawValue*PXIeInputWindowTag}
    var listenerLimit:Int {us+60000}
    func sharedAvailable(_ version:Int)->Bool {
        self == .standard || (version>=PXIeJointWindowAPI-0x51600000+5 && available(version))
    }
    func polls(_ word:Int)->Int? {
        let count=word&0xffff
        guard (1...81).contains(count),word>>16==(self == .standard ? 0:period) else {return nil}
        return count
    }
}

/// High token bits request one particular wait. The device decides
/// whether a later command is admissible. This never starts a loop.
struct InputWait:Equatable {
    let number:Int
    let canWait:Bool
    let holdoff:InputHoldoff
    let series:Bool
    let deadline:InputDeadline
    var repeated:Bool {series && number>1}
    func supports(_ depth:InputDepth,version:Int)->Bool {
        deadline.available(version) && (number==0 || depth.canRenew(version)) && holdoff.fits(depth,deadline:deadline,version:version) && (!series || depth.canRepeatCompleted(version))
    }
    static let once=InputWait()
    private init() {number=0;canWait=false;holdoff = .off;series=false;deadline = .standard}
    init?(_ n:Int,canWait:Bool=false,holdoff:InputHoldoff = .off,series:Bool=false,deadline:InputDeadline = .standard,version:Int=PXIeStampAPI-0x51600000+5) {
        guard deadline.available(version),deadline == .standard || (n==0 && !series && !canWait),
              !series || (version>=168 && n>=1 && !canWait),holdoff.available(version),(0...PXIeInputArmLimit).contains(n),
              n==0 || (version>=161 && version<=PXIeStampAPI-0x51600000+5),
              !canWait || (n>0 && n<PXIeInputArmLimit) else {return nil}
        number=n
        self.canWait=canWait
        self.holdoff=holdoff
        self.series=series
        self.deadline=deadline
    }
    init?(marker:UInt64) {
        let id=Int(marker>>32)
        guard let interval=InputHoldoff(rawValue:(id>>16)&15),
              let deadline=InputDeadline(rawValue:(id>>25)&3) else {return nil}
        self.init((id>>4)&7,canWait:id&PXIeInputRenewable != 0,holdoff:interval,series:id&PXIeInputSeriesTag != 0,
                  deadline:deadline,version:Int(marker&0xffff_ffff)-0x51600000+5)
    }
    init?(row:[String:Int]) {
        let flag=row["InputCanWait"] ?? 0
        let series=row["InputSeries"]==1
        guard flag==0 || flag==1,
              let deadline=InputDeadline.allCases.first(where:{$0.us == (row["InputDeadlineUS"] ?? PXIeInputDefaultUS)}),
              deadline != .standard || row["InputDeadlineUS"]==nil,
              let hold=InputHoldoff.allCases.first(where:{$0.ticks==row["InputHoldoffTicks",default:0]}),
              let depth=InputDepth(rawValue:row["InputTarget",default:2]) else {return nil}
        self.init(row["InputArm"] ?? 0,canWait:flag==1,holdoff:hold,series:series,deadline:deadline,version:row["ProbeVersion"] ?? 0)
        guard supports(depth,version:row["ProbeVersion"] ?? 0) else {return nil}
    }
    var suffix:[String] {holdoff.suffix+deadline.suffix+(number==0 ? []:[(series ? "series":"arm")+String(number)])}
    var prefix:UInt64 {holdoff.prefix | deadline.prefix | (number==0 ? 0:UInt64((series ? PXIeInputSeriesBase:PXIeInputArmBase)+number)<<48)}
    func tag(_ base:Int)->Int {
        let mode=series ? PXIeInputSeriesTag:0
        return base | mode | (deadline.rawValue*PXIeInputWindowTag) | (holdoff.rawValue<<16) | (number<<4) | (canWait ? PXIeInputRenewable:0)
    }
    func acceptsInitialRX(_ value:Int,version:Int=0)->Bool {
        if version>=305 && value==0x3c076 {return true}
        return number>1 ? value==0x3c076:series ? value==2:[0,2,0x4000].contains(value)
    }
}

/// The marker fixes the aperture, event capacity and file size together.
/// A partial (expired) receipt carries the same requested count.
/// The hardware stores eight sample groups per trigger tick. Keep the
/// original reference position as code zero, including old archives.
enum InputOrigin:Int,CaseIterable {
    case standard,quarter,half,threeQuarters
    var before:Int {self == .standard ? PXIeDepthPre:rawValue*((PXIeDepthPre+PXIeDepthPost)/4)}
    var after:Int {PXIeDepthPre+PXIeDepthPost-before}
    func jointTag(_ holdoff:InputHoldoff,depth:InputDepth = .two,deadline:InputDeadline = .standard)->UInt64 {
        guard let base=depth.jointLayout?.tag else {return 0}
        return UInt64(base+rawValue+4*holdoff.rawValue+deadline.rawValue*PXIeJointWindowUnit)<<40
    }
    func sharedAvailable(_ api:UInt64)->Bool {
        self == .standard || (api>=0x516000a0 && api<=UInt64(PXIeStampAPI))
    }
    func jointWord(_ api:UInt64,closed:Bool,holdoff:InputHoldoff = .off,depth:InputDepth = .two,deadline:InputDeadline = .standard)->UInt64 {
        guard let layout=depth.jointLayout else {return 0}
        let base=closed ? layout.success:layout.expired
        return (UInt64(holdoff.jointMarker(marker(base))|deadline.jointExtra)<<32)|api
    }
    static func shared(_ word:UInt64)->(origin:Self,depth:InputDepth,deadline:InputDeadline)? {
        let api=word&0xffff_ffff
        let version=Int(api)-0x51600000+5
        guard let hold=InputHoldoff(jointWord:word),
              let deadline=InputDeadline(rawValue:Int(word>>57)&3),
              deadline.sharedAvailable(version) else {return nil}
        for depth in [InputDepth.two,.four,.eight,.sixteen] where hold.fits(depth,deadline:deadline,version:version) {
            guard depth.permitsSharedInput(version:Int(api)-0x51600000+5) else {continue}
            for o in Self.allCases where o.sharedAvailable(api) {
                if o.jointWord(api,closed:true,holdoff:hold,depth:depth,deadline:deadline)==word ||
                    o.jointWord(api,closed:false,holdoff:hold,depth:depth,deadline:deadline)==word {return (o,depth,deadline)}
            }
        }
        return nil
    }
    init?(jointWord word:UInt64) {
        guard let match=Self.shared(word) else {return nil}
        self=match.origin
    }
    var lead:Int {before/8}
    var trail:Int {(PXIeDepthPre+PXIeDepthPost-before)/8+9}
    var suffix:[String] {self == .standard ? []:["pre"+String(25*rawValue)]}
    var prefix:UInt64 {UInt64(rawValue)<<40}
    func marker(_ base:Int)->Int {base+(rawValue<<8)}
    func available(_ api:UInt64)->Bool {self == .standard || (api>=0x51600099 && api<=UInt64(PXIeStampAPI))}
    init?(marker:UInt64) {
        let id=Int(marker>>32)
        guard let w=InputWait(marker:marker),let o=Self(rawValue:((id>>8)&15)-1),o.available(marker&0xffff_ffff),
              InputDepth.allCases.contains(where:{$0.available(marker&0xffff_ffff) && w.supports($0,version:Int(marker&0xffff_ffff)-0x51600000+5) && ((!w.canWait && w.tag(o.marker($0.success))==id) || w.tag(o.marker($0.expiry))==id)})
        else {return nil}
        self=o
    }
}

/// Size and deadlines of one disconnected train of comparator steps.
/// Two-card exports use a separate layout and version floor.
struct BurstLayout {
    let depth:InputDepth
    let request,marker:Int
    var count:Int {depth.rawValue}
    var points:Int {6*count-2}
    var timing:Int {24+2*points}
    var words:Int {timing+32+depth.eventCapacity+5}
    var extra:Int {count-4}
    var minimumUS:Int {518000+152000*extra}
    var armLimit:Int {PXIeBurstArmLimitUS+PXIeBurstExtraUS*extra}
    var totalLimit:Int {PXIeBurstTotalUS+PXIeBurstExtraUS*extra}
    func accepts(observations:Int,elapsed:Int)->Bool {
        (points...points+127).contains(observations) && (minimumUS..<armLimit).contains(elapsed)
    }
    init?(_ depth:InputDepth,version:Int) {
        guard version>=185,version<=PXIeStampAPI-0x51600000+5,
              depth == .four || version>=239 else {return nil}
        self.depth=depth
        switch depth {
        case .four: (request,marker)=(PXIeBurstRequest,PXIeBurstMarker)
        case .eight: (request,marker)=(PXIeBurstEightRequest,PXIeBurstEightMarker)
        case .sixteen: (request,marker)=(PXIeBurstSixteenRequest,PXIeBurstSixteenMarker)
        default: return nil
        }
    }
    init?(word:UInt64) {
        let version=Int(word&0xffff_ffff)-0x51600000+5
        guard let depth=InputDepth(rawValue:Int(word>>32)&255) else {return nil}
        self.init(depth,version:version)
        guard marker==Int(word>>32) else {return nil}
    }
}

/// One arm on A and one on B. Bind the wire version, card layout,
/// control-page receipt and file format before decoding either card.
struct JointStepLayout {
    let train:BurstLayout
    let marker,words,begin:Int
    let format:String
    var depth:InputDepth { train.depth }
    var count:Int { depth.rawValue }
    var finish:Int { 64+2*count }
    var front:Int { finish+8 }
    var meta:Int { front+16 }
    var trace:Int { meta+32 }
    var ordinals:Int { trace+depth.eventCapacity+5 }
    var tail:Int { words-2 }
    var delta:Int { finish-72 }
    var pages:Int { count*53 }
    var armLimit:Int { train.armLimit+32000 }
    var setupLimit:Int { PXIeBurstSetupLimitUS+PXIeBurstExtraUS*(count-4) }
    func word(_ api:UInt64)->UInt64 { UInt64(marker)<<32 | api }
    init?(_ depth:InputDepth, version:Int=PXIeStampAPI-0x51600000+5) {
        guard version >= (depth == .four ? 200:264),let train=BurstLayout(depth,version:version) else {return nil}
        self.train=train
        switch depth {
        case .four: (marker,words,begin,format)=(PXIeJointBurstMarker,PXIeJointBurstWords,PXIeJointBurstBegin,"SD200J03")
        case .eight: (marker,words,begin,format)=(PXIeJointEightMarker,PXIeJointEightWords,PXIeJointEightBegin,"SD200J05")
        case .sixteen: (marker,words,begin,format)=(PXIeJointSixteenMarker,PXIeJointSixteenWords,PXIeJointSixteenBegin,"SD200J06")
        default: return nil
        }
        guard words==train.words+34,ordinals+count<=tail else {return nil}
    }
    init?(word:UInt64) {
        let depth:InputDepth
        switch Int(word>>32) {
        case PXIeJointBurstMarker: depth = .four
        case PXIeJointEightMarker: depth = .eight
        case PXIeJointSixteenMarker: depth = .sixteen
        default: return nil
        }
        self.init(depth,version:Int(word&0xffff_ffff)-0x51600000+5)
    }
}

/// Wire format of a completed analog acquisition. The timing proof and
/// firmware API select the layout before the first read. File size and
/// reported page counts alone never advertise a wider DMA transaction.
enum FullReadLayout: Equatable, Sendable {
    case regular, legacyPair, segmented, pair, jointBlocks

    init(api:UInt64, depth:InputDepth, key:UInt64) {
        guard pxieTomicBufferLayout(api,UInt64(depth.rawValue),key) != 0 else { self = .regular; return }
        self = depth != .two ? .segmented:api>=UInt64(PXIePairBufferAPI) ? .pair:.legacyPair
    }
    init(marker:UInt64) {
        switch Int(marker>>32) {
        case PXIePairBufferMarker: self = .pair
        case PXIeBufferMarker: self = .legacyPair
        case PXIeSegmentBufferMarker: self = .segmented
        default: self = .regular
        }
    }
    var marker:Int? {
        switch self {
        case .pair: return PXIePairBufferMarker
        case .legacyPair: return PXIeBufferMarker
        case .segmented: return PXIeSegmentBufferMarker
        case .regular, .jointBlocks: return nil
        }
    }
    var readsPerSlot:Int {
        switch self {
        case .regular: return PXIeDepthCount+1
        case .segmented, .jointBlocks: return PXIeSegmentBufferFrames
        case .legacyPair: return PXIeBufferPerSlot
        case .pair: return PXIePairBufferPerSlot
        }
    }
    var pagesPerSlot:Int {
        switch self {
        case .regular: return readsPerSlot/13
        case .jointBlocks: return PXIeJointBlockPages
        case .segmented: return PXIeSegmentBufferPerSlot
        case .legacyPair, .pair: return readsPerSlot
        }
    }
    func allows(_ depth:InputDepth) -> Bool {
        switch self {
        case .regular: return true
        case .jointBlocks: return depth.rawValue>=2
        case .legacyPair, .pair: return depth == .two
        case .segmented: return depth.rawValue>=4
        }
    }
    func pages(_ depth:InputDepth) -> Int { pagesPerSlot*depth.rawValue }
    func transfers(_ depth:InputDepth) -> ClosedRange<Int> {
        let n=readsPerSlot*depth.rawValue
        return n...(n+((self == .regular || self == .segmented || self == .jointBlocks) ? 3*depth.rawValue:0))
    }
    // Indices are zero based. The short reference occupies the first
    // page of each record. Only its header, proof and payload are stored.
    func pageBytes(at index:Int) -> Int {
        guard self == .pair else { return PXIeFullBytes }
        return PXIePairProofBytes+(index%PXIePairBufferPerSlot==0 ? PXIeWaveBytes:PXIePairBufferWindow)
    }
    func bodyBytes(_ depth:InputDepth) -> Int {
        depth.rawValue*(pageBytes(at:0)+(pagesPerSlot-1)*pageBytes(at:1))
    }
}

enum InputDepth:Int,CaseIterable {
    case one=1,two=2,four=4,eight=8,sixteen=16
    // A fixed bias wait and an internal step test never share a marker.
    struct JointInputLayout {
        let firstVersion,words,tag,success,expired,begin:Int
        let format:String
        init(_ version:Int,_ words:Int,_ tag:Int,_ success:Int,_ expired:Int,_ begin:Int,_ format:String) {
            self.firstVersion=version; self.words=words; self.tag=tag
            self.success=success; self.expired=expired; self.begin=begin; self.format=format
        }
    }
    var jointLayout:JointInputLayout? {
        switch self {
        case .one:return nil
        case .two:return .init(143,PXIeJointWords,PXIeJointInputTag,PXIeJointInputMarker,
                               PXIeJointInputExpired,PXIeJointBegin,"SD200J02")
        case .four:return .init(201,PXIeJointFourWords,PXIeJointFourTag,PXIeJointFourMarker,
                                PXIeJointFourExpired,PXIeJointFourBegin,"SD200J04")
        case .eight:return .init(265,PXIeJointInputEightWords,PXIeJointInputEightTag,PXIeJointInputEightMarker,
                                 PXIeJointInputEightExpired,PXIeJointInputEightBegin,"SD200J07")
        case .sixteen:return .init(265,PXIeJointInputSixteenWords,PXIeJointInputSixteenTag,PXIeJointInputSixteenMarker,
                                   PXIeJointInputSixteenExpired,PXIeJointInputSixteenBegin,"SD200J08")
        }
    }
    func permitsSharedInput(version:Int)->Bool {
        guard let layout=jointLayout else {return false}
        return version>=layout.firstVersion && version<=PXIeStampAPI-0x51600000+5
    }
    // Arm 1 opts in. An explicit new request after an empty wait
    // needs both the signed receipt and the matching device lease.
    func canRenew(_ version:Int)->Bool {
        version >= (self == .sixteen ? 229:161) && version<=PXIeStampAPI-0x51600000+5
    }
    // A completed set may be rearmed only when the service can seal
    // the final reference and the retained count for this exact depth.
    func canRepeatCompleted(_ version:Int)->Bool {
        canRenew(version) && version >= (self == .two ? 168:Int(PXIeInputSeriesDepthAPI)-0x51600000+5)
    }
    var retainedCode:UInt64 {UInt64(rawValue.trailingZeroBitCount+1)}
    var minimumVersion:Int { self == .sixteen ? 196:self == .one ? 157:self == .two ? 113:155 }
    var success:Int { self == .one ? PXIeSingleMarker:self == .two ? PXIeInputMarker:self == .four ? PXIeFourMarker:self == .eight ? PXIeEightMarker:PXIeSixteenMarker }
    var expiry:Int { self == .one ? PXIeSingleExpired:self == .two ? PXIeInputExpired:self == .four ? PXIeFourExpired:self == .eight ? PXIeEightExpired:PXIeSixteenExpired }
    var eventCapacity:Int {5*rawValue+1}
    var receiptWords:Int {48+eventCapacity+5}
    // A locally generated reference has four tags and two latched
    // progress samples per record. A repeated pair keeps its original ABI.
    var localWords:Int {50+7*rawValue}
    var localLimitUS:Int {
        self == .two ? PXIeManualDeadlineUS:self == .sixteen ? PXIeLocalSixteenLimitUS:PXIeLocalMultiDeadlineUS
    }
    var localMinimumUS:Int {
        if self == .sixteen {
            let ticks=rawValue*(PXIeCrossPreTicks+PXIeCrossPostTicks)
            return (ticks-512+156)/157
        }
        return rawValue*PXIeManualQuietUS
    }
    var localPolls:ClosedRange<Int> {3*rawValue...(self == .two ? 112:rawValue*32+64)}
    func localAllowed(_ version:Int)->Bool {
        self == .two || (self != .one && version >= (self == .sixteen ? 197:182) &&
                         version<=PXIeStampAPI-0x51600000+5)
    }
    var localMarker:Int? {
        switch self {
        case .one:return nil
        case .two:return PXIeManualMarker
        case .four:return PXIeLocalFourMarker
        case .eight:return PXIeLocalEightMarker
        case .sixteen:return PXIeLocalSixteenMarker
        }
    }
    init?(local word:UInt64) {
        let api=Int(word&0xffff_ffff)
        guard let n=Self.allCases.first(where:{$0.localMarker==Int(word>>32)}),
              (0x5160006f...PXIeStampAPI).contains(api),n.localAllowed(api-0x51600000+5)
        else {return nil}
        self=n
    }
    func localRequest(round:Int,version:Int)->UInt64? {
        guard localAllowed(version),(1...PXIeFullPasses).contains(round),round==1 || self == .two else {return nil}
        let token=self == .two ? round-1:self == .four ? PXIeLocalFourRequest:
            self == .eight ? PXIeLocalEightRequest:PXIeLocalSixteenRequest
        return UInt64(token)<<32
    }
    var frames:Int {rawValue*(PXIeDepthCount+1)}
    var pages:Int {frames/13}
    var transfers:ClosedRange<Int> {frames...(frames+3*rawValue)}

    var span:Int {2*PXIeCrossStride/rawValue}
    /// Even a cached receipt has to fit the sum of the record apertures.
    /// Use the same rounded-up bound as the driver. The complete archive
    /// checks the actual timestamp span, including gaps between records.
    func completed(in us:Int,deadline:InputDeadline = .standard,holdoff:InputHoldoff = .off)->Bool {
        guard (1..<deadline.us).contains(us) else {return false}
        let ticks=InputOrigin.standard.lead+InputOrigin.standard.trail
        let required=ticks+(rawValue-1)*max(ticks,holdoff.ticks)
        return (self != .sixteen && deadline == .standard) || us*157+512>=required
    }
    func available(_ api:UInt64)->Bool {
        self == .two || (api>=UInt64(0x51600000+minimumVersion-5) && api<=UInt64(PXIeStampAPI))
    }
    init?(marker:UInt64) {
        let api=marker&0xffff_ffff,id=Int(marker>>32)
        guard let w=InputWait(marker:marker),let o=InputOrigin(marker:marker),
              let d=Self.allCases.first(where:{(!w.canWait && w.tag(o.marker($0.success))==id) || w.tag(o.marker($0.expiry))==id}),d.available(api),w.supports(d,version:Int(api)-0x51600000+5)
        else {return nil}
        self=d
    }
}

/// The raw fields are NI counter values. A Record number is one-based,
/// matching the waveform and archive APIs. No time or voltage conversion.
struct TimedSegment: Codable, Equatable {
    let record: Int
    let start, reference, sync, stopCount, referenceMinusStart: String
    let tdc: String?
    let referenceSpacing: String?

    static func decode(_ words:[UInt64],routed:Bool=false,records:Int=2,ordered:Bool=false,
                       localSteps:Bool=false) -> [Self]? {
        let tdc=routed ? 0 : PXIeEventHasTDC
        guard [1,2,4,8,16].contains(records),words.count==(4+tdc)*records,
              !localSteps || (tdc==1 && records>=4) else { return nil }
        var slots=Array(repeating:[UInt64](),count:8)
        // Only a complete, isolated start / reference triplet / stop
        // permits earlier arrival of a phase or sync word. Do not sort.
        func triplet(_ i:Int,_ j:Int) -> Bool {
            let h=5*j
            guard localSteps,(h+1...h+2).contains(i),slots[3].count==j,slots[2].count==j+1,
                  slots[4].count==j,
                  words[h]>>61==2 || (j>0 && words[h-1]>>61==2 && words[h]>>61==4),
                  words[h+4]>>61==4 || (j+1<records && words[h+4]>>61==2 && words[h+5]>>61==4)
            else {return false}
            return Set(words[(h+1)...(h+3)].map { Int($0>>61) }) == [3,5,7]
        }
        for (i,word) in words.enumerated() {
            let tag=Int(word>>61), value=word & 0x1fff_ffff_ffff_ffff
            if tdc==0 && tag != [2,3,7,4][i%4] { return nil }
            guard [2,3,4,5,7].contains(tag), value>0, slots[tag].count<records else { return nil }
            if ordered || records != 2 {
                let j=slots[tag].count
                if (tag==2 && j>slots[7].count) || (tag==3 && j>=slots[2].count) ||
                   (tag==4 && j>=slots[3].count) ||
                   ((tag==7 || tag==5) && j>=slots[3].count && !triplet(i,j)) {return nil}
            }
            slots[tag].append(value)
        }
        guard [2,3,4,7].allSatisfy({slots[$0].count==records}),
              slots[5].count==tdc*records else { return nil }
        var result=[Self]()
        var last:UInt64=0
        for index in 0..<records {
            let start=slots[2][index], ref=slots[3][index]
            guard last<start && start<ref && ref==slots[7][index] else { return nil }
            result.append(Self(record:index+1, start:String(start), reference:String(ref),
                               sync:String(slots[7][index]),
                               stopCount:String(slots[4][index]),referenceMinusStart:String(ref-start),
                               tdc:slots[5].isEmpty ? nil : String(slots[5][index]),
                               referenceSpacing:index>0 ? String(ref-last) : nil))
            last=ref
        }
        return result
    }
}

/// Bounded timing FIFO readout, started before the timing engine is armed.
/// Verify transfer and tag evidence separately from channel or time calibration.
struct DMAEvents: Encodable {
    let card: String
    let registryID: String
    let dma: DMALink
    let verified: Bool
    let transferVerified: Bool
    let pairObserved: Bool
    let timebaseVerified = false
    let synchronizationVerified = false
    let grantExhausted: Bool
    let flags: Int
    let tagMask: Int
    let originalTiming: Int
    let originalEvent: Int
    let packet: [Int]
    let limitBytes,descriptorBytes:Int
    let segments: [TimedSegment]
    let previousReference: String?
    let memoryState: [Int]
    let route: [Int]
    let gate: [Int]
    let credits: [Int]
    let observedBytes: Int
    let changedWords: Int
    let primePolls: Int
    let resetPolls: Int
    let transferPolls: Int
    let stableObservations: Int
    let streamState: [Int]
    let events: [TopazEvent]
    let hostWindowUS: [UInt64]
    let deferred:Bool?
    let zeroCreditChecks:Int?
    let statusAtCompletion:Int?
    let baselineChecks: Int
    let preArmCredit: Int
    let preArmCount: UInt64
    let startRaw: String?
    let referenceRaw: String?
    let stopRaw: String?

    static func published(_ p:[String:Int]) -> Bool {
        guard let length=p["EventsBytes"], let tags=p["EventsTags"] else { return false }
        let held=p["EventsCompletionStatus"] != nil
        if held || p["EventsDeferred"] != nil || p["EventsZeroCreditChecks"] != nil {
            guard p["EventsDeferred"]==1 && p["EventsZeroCreditChecks"]==4,
                  let status=p["EventsCompletionStatus"],status & 0x100==0 else { return false }
        }
        return p["EventsFailure"]==0 && p["EventsReady"]==1 && p["EventsRestored"]==1 &&
            p["EventsFlags"]==13959 && p["EventsDMA"]==0xeff && p["EventsRoute"]==1 &&
            p["EventsPrepared"]==3 && p["EventsCompleted"]==3 && p["EventsStopped"]==65535 &&
            (p["EventsReads"] ?? 0)>=222 && p["EventsBaseline"]==2 && [72,74].contains((p["EventsWrites"] ?? 0)-(held ? 1 : 0)) &&
            length==PXIeEventWordCount*8 && p["EventsChanged"]==length/8 &&
            tags==PXIeEventTagMask && tags.nonzeroBitCount==4+PXIeEventHasTDC &&
            DMALink.proof(p["EventsEvidence"] ?? 0,wide:true)
    }

    init(card:String, id:String, link:[UInt64], details v:[UInt64], trace t:[UInt64], previousReference prior:UInt64=0, routed:Bool=false, analog:Bool=false, localRepeat:Bool=false, loadMask:Int=0, depth:InputDepth = .two, origin:InputOrigin = .standard, holdoff:InputHoldoff = .off, inputSeries:Bool=false, inputDeadline:InputDeadline = .standard, internalBurst:Bool=false,sharedBurstReceiver:Bool=false,localSteps:Bool=false,jointRepeat:Bool=false,liveHandoff:Bool=false) throws {
        // The routed receiver also waits for A's internal comparator steps.
        // Neither mode extends the PCI bus master window.
        guard !jointRepeat || (depth == .four && prior>0 && (internalBurst || sharedBurstReceiver) &&
              (internalBurst ? card=="A" && localSteps:card=="B")),
              inputDeadline == .standard || (analog && !routed && !inputSeries && !internalBurst &&
              !localRepeat && !sharedBurstReceiver && prior==0),
              !localSteps || internalBurst, !sharedBurstReceiver || (card=="B" && routed && !analog && !internalBurst &&
              JointStepLayout(depth) != nil && !localRepeat && !inputSeries && loadMask==0 &&
              (prior==0 || jointRepeat) && origin == .standard && holdoff == .off),
              !internalBurst || (depth.rawValue>=4 && analog && !routed && (prior==0 || jointRepeat) &&
              !localRepeat && !inputSeries && loadMask==0 && origin == .standard && holdoff == .off)
        else {throw ScopeError("Invalid comparator self-test mode.")}
        let capacity=depth.eventCapacity
        limitBytes=capacity*8
        descriptorBytes=128*depth.rawValue
        guard holdoff.fits(depth,deadline:inputDeadline), inputSeries ? (analog && !localRepeat && !routed) :
              ((depth == .two && origin == .standard && holdoff == .off) ||
               (routed && !analog && !localRepeat && (prior==0 || jointRepeat) && (depth == .four || depth == .eight || depth == .sixteen) &&
                origin == .standard && holdoff == .off) || (analog && (prior==0 || jointRepeat) && !localRepeat && !routed)),
              v.count==PXIeStampScalars && t.count==capacity+5 else {
            throw ScopeError("Record event report length mismatch")
        }
        let info=Int(UInt32(truncatingIfNeeded:t[capacity]))
        let delayed=info&0x10000 != 0
        let trailer=t[capacity+4]
        let held=delayed && trailer>>32==0x434f4d50
        statusAtCompletion=held ? Int(trailer&0xffff_ffff) : nil
        guard (0...3).contains(loadMask),
              !liveHandoff || (analog && prior==0 && !internalBurst && !jointRepeat),
              loadMask==0 || ((routed || analog) && held && statusAtCompletion==(0xc03^loadMask)),
              !localRepeat || (routed && held && prior>UInt64(PXIeCrossPreTicks) && statusAtCompletion==(0xc03^loadMask)),
              !analog || (!routed && held && statusAtCompletion==(0xc03^loadMask)), prior < 1<<61,
              held ? (prior==0 || analog || localRepeat || jointRepeat) && trailer&0x100==0 : trailer==prior else { throw ScopeError("Final reference count from the previous round does not match") }
        previousReference=prior==0 ? nil : String(prior)
        let d=try DMALink(card:card,id:id,values:link,wide:true,stamp:true,liveHandoff:liveHandoff,eventReadout:true,rearmed:prior != 0,completionLatch:held,repeatedAnalog:analog && held && prior != 0,repeatedLocal:localRepeat,repeatedListener:jointRepeat && sharedBurstReceiver,eventRecords:depth.rawValue)
        func lo(_ i:Int)->Int { Int(UInt32(truncatingIfNeeded:v[i])) }
        func hi(_ i:Int)->Int { Int(v[i]>>32) }
        guard hi(0)<=1, lo(0)<=32767, hi(3)<=512, hi(5)<=512, lo(6)<=limitBytes, hi(6)<=capacity,
              lo(9)<=1024, hi(9)<=lo(9), lo(14)<=255, hi(14)<=1, lo(15)==limitBytes, hi(15)==descriptorBytes
        else { throw ScopeError("Record event fields are out of bounds") }
        self.card=card
        registryID=id
        dma=d
        flags=lo(0)
        originalTiming=lo(1)
        originalEvent=hi(1)
        packet=[lo(2),hi(2)]
        primePolls=hi(3)
        streamState=[lo(3),lo(4),hi(4),lo(5)]
        resetPolls=hi(5)
        observedBytes=lo(6)
        changedWords=hi(6)
        credits=[lo(7),hi(7),lo(8),hi(8)]
        transferPolls=lo(9)
        stableObservations=hi(9)
        memoryState=[lo(10),hi(10)]
        gate=[lo(11),hi(11)]
        route=[lo(12),hi(12),lo(13),hi(13)]
        tagMask=lo(14)
        let begin=t[capacity+2], end=t[capacity+3]
        hostWindowUS=[begin,end]
        deferred=delayed ? true : nil
        zeroCreditChecks=delayed ? info>>17 : nil
        baselineChecks=info & 0xffff
        preArmCredit=Int(t[capacity]>>32)
        preArmCount=t[capacity+1]
        grantExhausted=observedBytes==limitBytes
        let setup = [0,4].contains(originalTiming) && [0,2].contains(originalEvent) &&
            [[0,0],[0,16],[16,16]].contains(packet) && memoryState==[0xd3,0xd3] &&
            gate==[0x9999c010,0x9999c010] && [0,8192].contains(lo(12)) && hi(12)==8192 &&
            lo(13)==8192 && hi(13)==lo(12) && d.registerWrites==(lo(12)==0 ? 74 : 72)+(held ? 1 : 0)
        let extra=(internalBurst || sharedBurstReceiver) ? PXIeBurstExtraUS*(depth.rawValue-4):0
        let limit=(internalBurst || sharedBurstReceiver) ? PXIeBurstSetupLimitUS+extra:((routed || analog) ? 350000:50000)
        let flow = begin>0 && end>=begin && end-begin<UInt64(limit) && primePolls>0 && resetPolls>0 && stableObservations==2 &&
            lo(3) & ~0x40000==0x401 && lo(4) & 0x470f==0x101 && hi(4) & 0x470f==0x101 &&
            lo(5) & ~0x40000==0x402 && d.streamStates[1]==String(format:"0x%08X",UInt32(lo(5)))
        let stableCount = prior == 0 ? preArmCount<=40 && preArmCount%8==0 :
            (analog || localRepeat || jointRepeat) &&
            (preArmCount==0 || preArmCount==(localRepeat ? 64:UInt64((sharedBurstReceiver ? 32:40)*depth.rawValue)))
        let baseline=delayed ? (held && zeroCreditChecks==4 && preArmCredit==0 && stableCount &&
            hi(7)<=limitBytes && d.registerReads>=232) :
            (info>>17==0 && hi(7)==limitBytes && preArmCredit==limitBytes && preArmCount==0)
        let counts = baseline && d.transferredBytes==UInt64(observedBytes) && changedWords*8==observedBytes &&
            lo(7)==0 && baselineChecks==2 && lo(8)<=hi(7) && hi(8)<=lo(8) &&
            credits.allSatisfy { $0%8==0 } && hi(8)==limitBytes-observedBytes
        let valid = (!routed || held) && d.verified && flags==13959 && hi(0)==1 && setup && flow && counts
        let words=valid ? Array(t.prefix(changedWords)) : []
        guard t[words.count..<capacity].allSatisfy({$0==0}) else {
            throw ScopeError("Event cache exceeds the verified DMA range")
        }
        var mask=0
        for (index,word) in words.enumerated() {
            var guardWord:UInt64=0
            for byte in 0..<8 {
                let i=index*8+byte
                guardWord |= UInt64(UInt8(truncatingIfNeeded:0x79 ^ i ^ (i>>8))) << (byte*8)
            }
            guard word != UInt64.max && word != guardWord else { throw ScopeError("Event cache contains an invalid word") }
            let tag=Int(word>>61)
            mask |= 1<<tag
        }
        events=words.map(TopazEvent.init)
        pairObserved=mask & 0x18==0x18
        transferVerified=valid && mask==tagMask && (hi(14)==1)==pairObserved
        segments=transferVerified ? TimedSegment.decode(words,routed:routed,records:depth.rawValue,ordered:origin != .standard || holdoff != .off || inputSeries || inputDeadline != .standard,localSteps:localSteps) ?? [] : []
        verified=transferVerified && pairObserved && !grantExhausted &&
            mask==(routed ? 0x9c : PXIeEventTagMask) && segments.count==depth.rawValue &&
            (UInt64(segments[0].start) ?? 0)>prior
        startRaw=events.first { $0.tag==2 }?.raw
        referenceRaw=events.first { $0.tag==3 }?.raw
        stopRaw=events.first { $0.tag==4 }?.raw
    }
}

struct TimedReport: Encodable {
    let card: String
    let registryID: String
    let record: FiniteRecord
    let events: DMAEvents
    let registerReads: Int
    let registerWrites: Int
    let verified: Bool

    init(record: FiniteRecord, events: DMAEvents) throws {
        guard record.card==events.card && record.registryID==events.registryID else {
            throw ScopeError("Onboard recording and events come from different devices")
        }
        self.record=record
        self.events=events
        card=record.card
        registryID=record.registryID
        registerReads=record.registerReads+events.dma.registerReads
        registerWrites=record.registerWrites+events.dma.registerWrites
        verified=record.verified && record.rearmed==(events.previousReference != nil) &&
            (!record.softwareReference || (record.referencePulseCount==2 && record.progressVerified)) &&
            events.verified && events.dma.busMasterWindowUS < 50_000
    }
}

