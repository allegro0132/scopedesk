import Foundation
import Darwin

/// The selector set is closed. User input never specifies a clock word,
/// DMA window, credit, address, or arbitrary integer decimation.
enum RollingRate: Int, CaseIterable, Codable, Sendable {
    case mb4=4, mb20=20, mb80=80, mb125=125, mb200=200, mb250=250, mb263=263, mb270=270,
         mb278=278, mb370=370, mb400=400,
         mb500=500, mb526=526, mb556=556, mb588=588, mb625=625, mb667=667
    // Raw values are the stable rate keys (10,000 / D), not mono payload sizes.
    case singleD12=833, singleD10=1000, singleD9=1111, singleD8=1250
    var method:UInt32 {
        switch self {
        case .mb4: return UInt32(PXIeRolling4)
        case .mb20: return UInt32(PXIeRolling20)
        case .mb80: return UInt32(PXIeRolling80)
        case .mb125: return UInt32(PXIeRolling125)
        case .mb200: return UInt32(PXIeRolling200)
        case .mb250: return UInt32(PXIeRolling250)
        case .mb263: return UInt32(PXIeRolling263)
        case .mb270: return UInt32(PXIeRolling270)
        case .mb278: return UInt32(PXIeRolling278)
        case .mb370: return UInt32(PXIeRolling370)
        case .mb400: return UInt32(PXIeRolling400)
        case .mb526: return UInt32(PXIeRolling526)
        case .mb588: return UInt32(PXIeRolling588)
        case .mb500: return UInt32(PXIeRolling500)
        case .mb556: return UInt32(PXIeRolling556)
        case .mb625: return UInt32(PXIeRolling625)
        case .mb667: return UInt32(PXIeRolling667)
        case .singleD12: return UInt32(PXIeRollingCH0D12)
        case .singleD10: return UInt32(PXIeRollingCH0D10)
        case .singleD9: return UInt32(PXIeRollingCH0D9)
        case .singleD8: return UInt32(PXIeRollingCH0D8)
        }
    }
    var selector:UInt64 {UInt64(method)}
    var singleOnly:Bool {PXIeRollingInput(selector) != 0}
    // Only for validating a previous, stopped driver receipt. New single
    // arms require the current protocol on the exact bound service.
    func admitsSingleReceipt(_ revision:Int?)->Bool {
        let first = self == .singleD9 ? 3:singleOnly ? 2:1
        guard let revision else {return false}
        return revision>=first && revision<=Int(PXIeSingleLiveProtocol)
    }
    func selector(for input:Int?)->UInt64? {
        guard let input else {return singleOnly ? nil:selector}
        guard (0...1).contains(input) else {return nil}
        let code=PXIeRollingSingleMethod(selector,UInt32(input))
        return code==0 ? nil:UInt64(code)
    }
    var pairSelector:UInt64? {
        switch self {
        case .mb4: return UInt64(PXIeRollingPair4)
        case .mb20: return UInt64(PXIeRollingPair20)
        case .mb80: return UInt64(PXIeRollingPair80)
        case .mb200: return UInt64(PXIeRollingPair200)
        case .mb250: return UInt64(PXIeRollingPair250)
        case .mb263: return UInt64(PXIeRollingPair263)
        case .mb270: return UInt64(PXIeRollingPair270)
        case .mb278: return UInt64(PXIeRollingPair278)
        default: return nil
        }
    }
    static let pairVersion=Int(PXIeRollingPairAPI)-0x51600000+5
    static func choices(paired:Bool,version:Int?,single:Bool=false,d27:Bool=false)->[Self] {
        let limit=version ?? TomicFrontPreset.current
        // The 625 MB/s bench selector reached the board backlog stop
        // on both ports. Keep it available for diagnostics and replay.
        return allCases.filter {($0 != .mb370 || d27) && $0 != .singleD8 && (!$0.singleOnly || single) && $0.firstVersion<=limit && (!paired || $0.pairSelector != nil)}
    }
    var divisor:Int {Int(PXIeRollingDivisor(selector))}
    var period:Double {Double(divisor*4)/5}
    var bytesPerSecond:Double {1e10/Double(divisor)}
    var samplesPerSecond:Double {2.5e9/Double(divisor)}
    var firstVersion:Int {
        switch self {
        case .mb370,.singleD12,.singleD10,.singleD9,.singleD8: return 309
        case .mb263,.mb270: return Int(PXIeIntermediateRollingAPI)-0x51600000+5
        case .mb250,.mb278,.mb526,.mb588: return Int(PXIeExtendedRollingAPI)-0x51600000+5
        case .mb556,.mb625: return Int(PXIeFineRollingAPI)-0x51600000+5
        default: return 293
        }
    }
    var block:Int {Int(PXIeRollingBlock(selector))}
    // Leave room for the recording writer to read the previous DMA block.
    var minimumWindowMiB:Int {large ? 16:1}
    var windowSizes:[Int] {RollingMemory.sizes.filter {$0>=minimumWindowMiB}}
    var large:Bool {PXIeRollingMapping(selector)==PXIeSweep8M}
    var mappedBytes:Int {large ? PXIeEightBytes:PXIeRingBytes}
    var label:String {
        String(format:"%.4g MB/s · %.5g MS/s/ch",bytesPerSecond/(singleOnly ? 2e6:1e6),samplesPerSecond/1e6)
    }
}

/// Distance in bytes beyond the cursor required for this transfer. On a
/// turn the tail already needs a full head window. Subtracting the normal
/// read-ahead and guard avoids making every seam look like a stall.
struct RollingBacklog: Codable, Equatable, Sendable {
    static let firstVersion=Int(PXIeFineRollingAPI)-0x51600000+5
    static let warning=UInt64(PXIeRingStride)/4
    static let limit=UInt64(PXIeRingStride)/2
    let latestBytes,peakBytes:UInt64
    var tripped:Bool {peakBytes>=Self.limit}

    init(_ bytes:UInt64,after previous:Self?=nil) {
        latestBytes=bytes
        peakBytes=max(bytes,previous?.peakBytes ?? 0)
    }

    init(_ a:Self,_ b:Self) {
        latestBytes=max(a.latestBytes,b.latestBytes)
        peakBytes=max(a.peakBytes,b.peakBytes)
    }

    func valid(rate:RollingRate,frames:Int,last:PXIeRollingPath,cursor:UInt64)->Bool {
        let first=UInt64(rate.block+PXIeStreamOverlap+PXIeStreamGuard+64)
        return latestBytes%64==0 && peakBytes%64==0 && latestBytes<=peakBytes &&
            peakBytes<UInt64(PXIeRingStride-PXIeStreamGuard)-first &&
            (frames>1 || latestBytes==peakBytes) && cursor>last.ready &&
            latestBytes<cursor-last.ready && peakBytes<cursor-first
    }
}

// Only count intervals bracketed by two increasing, incomplete hardware
// byte counts on *both* cards. Simultaneous grants alone are insufficient.
struct RollingParallelDMA: Codable, Equatable, Sendable {
    var measured=0,overlapping=0
    var overlapUS:UInt64=0,maximumUS:UInt64=0
    mutating func include(_ a:PXIeRollingDMA,_ b:PXIeRollingDMA) {
        guard a.lastBytes>a.firstBytes,b.lastBytes>b.firstBytes,
              a.lastUS>a.firstUS,b.lastUS>b.firstUS else {return}
        measured+=1
        let start=max(a.firstUS,b.firstUS),end=min(a.lastUS,b.lastUS)
        if end>start {
            overlapping+=1
            overlapUS+=end-start
            maximumUS=max(maximumUS,end-start)
        }
    }
    func valid(_ r:RollingReceipt)->Bool {
        guard r.launch != nil,(0...r.frames).contains(measured),(0...measured).contains(overlapping),
              maximumUS<30000,maximumUS<=UInt64(r.maximumMasterUS),overlapUS<=r.elapsedUS else {return false}
        if overlapping==0 {return maximumUS==0 && overlapUS==0}
        return maximumUS>0 && overlapUS>=maximumUS+UInt64(overlapping-1) &&
            overlapUS<=maximumUS*UInt64(overlapping)
    }
}

struct RollingReceipt: Codable, Equatable, Sendable {
    let card,registryID:String
    let version,round:Int
    let rate:RollingRate
    let capacityBytes,retainedBytes:Int
    let acquiredBytes,firstGroup,droppedFromHistory:UInt64
    let frames,laps,peakOutstanding,maximumMasterUS:Int
    let startCursor,previousStop,finalCursor,stopCursor,elapsedUS:UInt64
    let elapsedHostUS:UInt64
    let nominalBytesPerSecond,measuredBytesPerSecond:Double
    let sampleIntervalNS:Double
    let centers:[Int]
    let restored:Bool
    var backlog:RollingBacklog? = nil
    var launch:RingStart? = nil
    // A grown ring may still be filling after its old head was overwritten.
    var resizeFloor:UInt64? = nil
    var parallelDMA:RollingParallelDMA? = nil
    var sampledInput:Int? = nil
    var samplesPerGroup:Int {sampledInput==nil ? 2:4}
    var retainedSamples:Int {retainedBytes/8*samplesPerGroup}

    /// Validate archive geometry independently of any current service.
    /// The file carries the final retained interval, possibly starting in
    /// the middle of a device lap. It cannot be supplied for a new ARM.
    private var repeatedStart:Bool {version>=Int(PXIeRollingRearmAPI)-0x51600000+5 && previousStop != 0}
    func validateForReplay() throws {
        var path=PXIeRollingPath()
        let floor=resizeFloor ?? 0
        if resizeFloor != nil {
            guard floor>0,floor%UInt64(RollingMemory.tile)==0,floor<acquiredBytes,
                  acquiredBytes-floor>=UInt64(rate.minimumWindowMiB)<<20,acquiredBytes-floor<UInt64(max(0,capacityBytes))
            else {throw RollingMemory.invalid}
        }
        guard let method=rate.selector(for:sampledInput),
              sampledInput==nil || (launch==nil && version>=309),
              (rate.firstVersion...TomicFrontPreset.current).contains(version),["A","B"].contains(card),
              registryID.hasPrefix("0x"),let entry=UInt64(registryID.dropFirst(2),radix:16),
              entry>0,registryID=="0x"+String(entry,radix:16),
              (1...65535).contains(round),restored,centers.count==2,
              centers.allSatisfy({(1..<65535).contains($0)}),
              rate.windowSizes.contains(where:{$0<<20==capacityBytes}),
              frames>0,frames<=Int(PXIeRollingMaxFrames),
              (1...min(frames,PXIeBulkSlots)).contains(peakOutstanding),
              maximumMasterUS>0,maximumMasterUS<Int(PXIeRollingLeaseUS),
              PXIeRollingBoundary(rate.selector,UInt32(frames)) != 0,
              PXIeRollingAt(rate.selector,UInt32(frames-1),&path) != 0,
              acquiredBytes==path.end,
              retainedBytes==min(UInt64(capacityBytes),acquiredBytes-floor),
              droppedFromHistory==acquiredBytes-UInt64(retainedBytes),
              firstGroup==droppedFromHistory/8,droppedFromHistory%8==0,
              laps==Int(acquiredBytes/UInt64(PXIeRingStride)),
              (previousStop==0)==(round==1),previousStop%64==0,
              startCursor%64==0,startCursor>=64,
              startCursor<UInt64(rate.block+PXIeStreamOverlap+PXIeStreamGuard+64),
              stopCursor>=finalCursor,PXIeRollingWithin(&path,finalCursor) != 0,
              PXIeRollingWithin(&path,stopCursor) != 0,
              (version>=RollingBacklog.firstVersion) == (backlog != nil),
              backlog?.valid(rate:rate,frames:frames,last:path,cursor:finalCursor) != false,
              elapsedUS>0,elapsedHostUS>0,elapsedUS<UInt64(frames)*UInt64(PXIeRollingWindowUS(method)),
              parallelDMA?.valid(self) != false,
              sampleIntervalNS==Double(rate.period)*0.5,
              abs(nominalBytesPerSecond*Double(samplesPerGroup)/2/rate.bytesPerSecond-1)<1e-14,
              abs(measuredBytesPerSecond*Double(elapsedUS)/Double(acquiredBytes)*1e-6-1)<1e-14
        else {throw RollingMemory.invalid}
        if let launch {
            let words=launch.words
            guard version>=RollingRate.pairVersion,rate.pairSelector != nil,peakOutstanding==1,
                  words.count==32,words[0]&0xffff_ffff==UInt64(version-5+0x51600000),
                  words[26]>>32==0xc03,words[27]&0xffff_ffff==0xc03,
                  words[23]>>32<=startCursor,words[31]>=words[12],
                  words[31]-words[12]>=elapsedUS,words[31]>=words[30],
                  words[31]-words[30]<=elapsedHostUS else {throw RollingMemory.invalid}
            _=try StartProof.inspect(words,card:card,entry:entry,replay:true,stream:true,liveFrames:frames,
                                     liveRearm:repeatedStart)
        }
    }

    /// Match complete payload intervals. The driver journals can be at
    /// different rounds when an earlier single-card Live run took place.
    @discardableResult func validatePair(_ other:Self) throws -> DuoStart {
        try validateForReplay()
        try other.validateForReplay()
        guard card=="A",other.card=="B",registryID != other.registryID,version==other.version,
              frames==other.frames,rate==other.rate,capacityBytes==other.capacityBytes,
              acquiredBytes==other.acquiredBytes,firstGroup==other.firstGroup,
              retainedBytes==other.retainedBytes,elapsedHostUS==other.elapsedHostUS,
              let a=launch,let b=other.launch,
              let ia=UInt64(registryID.dropFirst(2),radix:16),
              let ib=UInt64(other.registryID.dropFirst(2),radix:16),
              parallelDMA==other.parallelDMA,
              max(a.words[11],b.words[7])<min(a.words[12]+elapsedUS,b.words[12]+other.elapsedUS),
              parallelDMA != nil || a.words[12]+elapsedUS < b.words[12]+other.elapsedUS,
              max(a.words[12]+elapsedUS,b.words[12]+other.elapsedUS)<=min(a.words[31],b.words[31])
        else {throw RollingMemory.invalid}
        let event=try DuoStart.check([a,b],ids:[ia,ib],liveFrames:frames,liveRearm:[repeatedStart,other.repeatedStart])
        guard event.pulses==1,event.route=="PXI_Trig0",event.source=="A" else {throw RollingMemory.invalid}
        return event
    }
}

/// A display trigger never changes the acquisition. Capture continues into
/// the ring on a missing edge. A fixed selection uses absolute group indices
/// and never snaps to a newer range after a wrap.
struct RollingDetail:Equatable,Sendable {
    static let sizes=[64,256,1024,4096]
    enum Edge:Int,CaseIterable,Sendable {
        case free,up0,down0,up1,down1
        var input:Int {self == .up1 || self == .down1 ? 1:0}
        var rising:Bool {self == .up0 || self == .up1}
    }
    let samples:Int
    var edge:Edge = .free
    var threshold:Int=0
    var startGroup:UInt64?
    static let scanLimit=131072
    var valid:Bool {
        Self.sizes.contains(samples) && (-510...509).contains(threshold)
            && (startGroup==nil || edge == .free)
    }

    /// Use the most recent confirmed crossing, with a two-code hysteresis
    /// on either side. The interpolated marker is display metadata. All
    /// points are original codes, including the other input at that time.
    fileprivate func render(_ copy:Data,begin:UInt64,progress:RollingMemory.Progress) -> RollingMemory.View {
        copy.withUnsafeBytes { (buffer:UnsafeRawBufferPointer) in
            let n=buffer.count/progress.bytesPerSample
            func code(_ sample:Int,_ ch:Int)->Int16 {
                if let input=progress.sampledInput,input != ch {return 0}
                let at=progress.sampledInput==nil ? 4*sample+2*ch:2*sample
                return Int16(littleEndian:buffer.loadUnaligned(fromByteOffset:at,as:Int16.self)) >> 6
            }
            let lead=samples/4
            var at=n-samples
            var anchor:Double?
            if edge != .free && n>=samples {
                let direction=edge.rising ? 1:-1
                var armed=false,crossed:Int?,fraction=0.0
                var previous=0
                for i in 0..<n {
                    let v=(Int(code(i,edge.input))-threshold)*direction
                    if v <= -2 {armed=true}
                    if v<0 {crossed=nil}
                    if armed && previous<0 && v>=0 {
                        crossed=i
                        fraction=Double(-previous)/Double(v-previous)
                    }
                    if v>=2,let k=crossed {
                        if k>=lead && k<=n-samples+lead {
                            at=k-lead
                            anchor=Double(lead-1)+fraction
                        }
                        armed=false
                        crossed=nil
                    }
                    previous=v
                }
            }
            var out=[PXIeRollingTile]()
            out.reserveCapacity(samples)
            for i in at..<(at+samples) {
                let a=code(i,0),b=code(i,1)
                out.append(PXIeRollingTile(lo0:a,hi0:a,lo1:b,hi1:b,sum0:0,sum1:0,squares0:0,squares1:0,first0:a,first1:b))
            }
            let first=begin+UInt64(at)
            return .init(progress:progress,firstSample:first,endSample:first+UInt64(samples),columns:out,
                         detail:self,crossing:anchor)
        }
    }
}

/// Single writer, multiple readers. No copy of the complete session or
/// work queue grows with run time. A tail stays outside the visible ring
/// until both full head copies agree. Absolute group numbers never wrap.
final class RollingMemory: @unchecked Sendable {
    static let sizes=[1,2,4,8,16,32,64,128,256,512,1024,2048]
    static var invalid:ScopeError {ScopeError("Invalid live capture data, read/write order or device state")}
    static let tile=Int(PXIeRollingTileBytes)
    let rate:RollingRate
    let sampledInput:Int?
    let selector:UInt64
    var samplesPerGroup:Int {sampledInput==nil ? 2:4}
    var bytesPerSample:Int {8/samplesPerGroup}
    var activeInputs:[Int] {sampledInput.map {[$0]} ?? [0,1]}
    var nominalBytesPerSecond:Double {rate.samplesPerSecond*Double(bytesPerSample)}
    private var limit:Int
    var capacity:Int {lock.withLock {limit}}
    private var floor:UInt64=0
    private var closing=false
    let companion:RollingMemory?
    let stopAfterBytes:UInt64?
    // One spare MiB lets the first and last partial banks coexist. Resizing
    // remaps references by absolute bank number without copying the payload.
    private final class Bank {
        static let size=1<<20
        let bytes:UnsafeMutableRawPointer
        init() throws {
            guard let storage=malloc(Self.size) else {throw RollingMemory.invalid}
            bytes=storage
        }
        deinit {free(bytes)}
    }
    private var banks:[Bank]
    private var tiles:UnsafeMutablePointer<PXIeRollingTile>
    private let lock=NSLock()
    private var written:UInt64=0
    private var frameCount=0
    private var high=0
    private var backlog:RollingBacklog?
    private var lastUS:UInt64=0
    private var ended:RollingReceipt?
    private var failed=false
    // The receiver must be able to service control and return DMA slots
    // while the history writer, renderer or a resize owns the bank lock.
    // When both are needed, take the bank lock first.
    private let controlLock=NSLock()
    private var stopping=false
    private var pendingWrites=0
    var previewBacklogged:Bool {controlLock.withLock {pendingWrites>=2}}
    func beginHistoryWrite() {controlLock.withLock {pendingWrites+=1}}
    func endHistoryWrite() {controlLock.withLock {pendingWrites-=1}}
    #if PXIE_TEST_ROLLING
    func withHistoryLocked(_ body:() throws -> Void) rethrows {try lock.withLock(body)}
    #endif

    /// Per-input affine conversion for an immutable view. Install it from
    /// the checked front-end plan before the first frame. Neither the ring
    /// nor the trigger comparator ever receives a converted sample.
    struct Preview:Sendable,Equatable {
        let card,registryID:String
        let version,round:Int
        let scales:[CenteredLevels.Scale]

        func matches(_ r:RollingReceipt)->Bool {
            card==r.card && registryID==r.registryID && version==r.version &&
                round==r.round && scales.map(\.offsetDAC)==r.centers
        }
    }
    private var preview:Preview?

    func installPreview(_ value:Preview) throws {
        lock.lock()
        defer {lock.unlock()}
        guard !failed,ended==nil,written==0,frameCount==0,preview==nil,
              value.card=="A" || value.card=="B",!value.registryID.isEmpty,
              (1...65535).contains(value.round),value.scales.count==2,
              value.scales.enumerated().allSatisfy({ i,s in
                  s.input==i && s.columns==[i,i+2] && (0...65535).contains(s.offsetDAC) &&
                  s.mvPerCode>0 && s.mvPerCode<10 && abs(s.zeroMV)<1000
              }) else {throw Self.invalid}
        preview=value
    }

    struct Progress:Sendable {
        let bytes:UInt64
        let retained:Int
        let capacity:Int
        let frames:Int
        let highWater:Int
        let backlog:RollingBacklog?
        let elapsedUS:UInt64
        let stopping:Bool
        var sampledInput:Int?=nil
        var samplesPerGroup:Int {sampledInput==nil ? 2:4}
        var bytesPerSample:Int {8/samplesPerGroup}
        var samples:Int {retained/bytesPerSample}
        var tileSamples:Int {RollingMemory.tile/bytesPerSample}
        var firstSample:UInt64 {groups.lowerBound*UInt64(samplesPerGroup)}
        var endSample:UInt64 {bytes/UInt64(bytesPerSample)}
        var groups:Range<UInt64> {(bytes-UInt64(retained))/8..<bytes/8}
        // Restrict readers to the newest complete tiles without changing
        // the ring, its recording cursor or the physical retention floor.
        func latest(samples:Int,skipping:Int=0)->Self {
            precondition(samples>0 && samples%tileSamples==0)
            precondition(skipping>=0 && skipping%tileSamples==0 && skipping<=self.samples)
            let skip=skipping*bytesPerSample
            return Self(bytes:bytes-UInt64(skip),retained:min(retained-skip,samples*bytesPerSample),capacity:capacity,frames:frames,
                        highWater:highWater,backlog:backlog,elapsedUS:elapsedUS,stopping:stopping,sampledInput:sampledInput)
        }
        var laps:UInt64 {bytes/UInt64(PXIeRingStride)}
        var throughput:Double {elapsedUS==0 ? 0:Double(bytes)/Double(elapsedUS)}
        // A can be one verified window ahead of B. Only sample indices
        // still in both memories count toward a four-channel snapshot.
        func intersection(_ b:Self) -> Self? {
            guard capacity==b.capacity,sampledInput==nil,b.sampledInput==nil else {return nil}
            let last=min(bytes,b.bytes),first=max(bytes-UInt64(retained),b.bytes-UInt64(b.retained))
            guard last>=first else {return nil}
            let lag:RollingBacklog?
            if let backlog,let other=b.backlog {lag=RollingBacklog(backlog,other)}
            else {lag=backlog ?? b.backlog}
            return Self(bytes:last,retained:Int(last-first),capacity:capacity,
                        frames:min(frames,b.frames),highWater:max(highWater,b.highWater),backlog:lag,
                        elapsedUS:max(elapsedUS,b.elapsedUS),stopping:stopping || b.stopping)
        }
    }
    struct View:Sendable {
        let progress:Progress
        let firstSample,endSample:UInt64
        var firstGroup:UInt64 {firstSample/UInt64(progress.samplesPerGroup)}
        let columns:[PXIeRollingTile]
        let detail:RollingDetail?
        let crossing:Double?
        var other:[PXIeRollingTile]?=nil
        var triggerOnB=false
        var preview:Preview?=nil
        var peerPreview:Preview?=nil

        func displayScales(card:String)->[CenteredLevels.Scale]? {
            guard let preview,preview.card==card else {return nil}
            if other==nil {return preview.scales}
            guard card=="A",let peerPreview,peerPreview.card=="B" else {return nil}
            return preview.scales+peerPreview.scales
        }
    }

    init(rate:RollingRate,capacityMiB:Int,paired:Bool=false,bufferSamples:Int?=nil,sampledInput:Int?=nil) throws {
        guard let method=rate.selector(for:sampledInput),
              sampledInput==nil || (!paired && bufferSamples==nil) else {throw Self.invalid}
        self.selector=method
        self.sampledInput=sampledInput
        if let samples=bufferSamples {
            guard samples>0,samples<=524288,samples%2==0 else {throw Self.invalid}
            stopAfterBytes=UInt64(samples)*4
        } else {stopAfterBytes=nil}
        guard rate.windowSizes.contains(capacityMiB),!paired || rate.pairSelector != nil else {throw Self.invalid}
        let n=capacityMiB<<20
        guard n>=2*rate.block,n%Self.tile==0 else {throw Self.invalid}
        try StreamMemory.require((paired ? 2:1)*(n+Bank.size+n/Self.tile*MemoryLayout<PXIeRollingTile>.stride+rate.mappedBytes+4*rate.block))
        companion=paired ? try RollingMemory(rate:rate,capacityMiB:capacityMiB,bufferSamples:bufferSamples):nil
        banks=try (0...capacityMiB).map {_ in try Bank()}
        guard let bins=malloc(n/Self.tile*MemoryLayout<PXIeRollingTile>.stride) else {
            throw Self.invalid
        }
        tiles=bins.bindMemory(to:PXIeRollingTile.self,capacity:n/Self.tile)
        self.rate=rate
        limit=n
    }
    deinit {free(tiles)}

    func resize(capacityMiB:Int) throws {
        try Self.resize([self,companion].compactMap {$0},capacityMiB:capacityMiB)
    }

    /// A shared start can have more than one listener. Allocate before
    /// locking, then publish one geometry for every ring or none. Callers
    /// must pass the fixed lease order. The commit only publishes a value.
    static func resize(_ boards:[RollingMemory],capacityMiB:Int,commit:()->Void={}) throws {
        guard let first=boards.first,first.rate.windowSizes.contains(capacityMiB),
              Set(boards.map(ObjectIdentifier.init)).count==boards.count,
              boards.allSatisfy({$0.rate==first.rate}) else {throw Self.invalid}
        let old=first.capacity,n=capacityMiB<<20
        if old==n {return}
        let extra=max(0,n-old),indexSize=n/Self.tile*MemoryLayout<PXIeRollingTile>.stride
        if extra>0 {try StreamMemory.require(boards.count*(extra+indexSize))}
        let added=try boards.map {_ in try (0..<(extra/Bank.size)).map {_ in try Bank()}}
        var indexes=[UnsafeMutablePointer<PXIeRollingTile>]()
        var retired=[[Bank]]()
        defer {
            for index in indexes {free(index)}
            withExtendedLifetime(retired) {}
        }
        for _ in boards {
            guard let storage=malloc(indexSize) else {throw Self.invalid}
            indexes.append(storage.bindMemory(to:PXIeRollingTile.self,capacity:n/Self.tile))
        }
        // Stop and seal must observe identical geometry even between
        // individual DMA offers. No mapping or DMA descriptor is resized.
        for board in boards {board.lock.lock()}
        defer {for board in boards.reversed() {board.lock.unlock()}}
        guard boards.allSatisfy({$0.limit==old && !$0.failed && !$0.stopRequested && !$0.closing &&
                                   $0.ended==nil && $0.stopAfterBytes==nil}) else {throw Self.invalid}
        let newest=boards.map(\.written).max() ?? 0
        let keep=UInt64(min(old,n))
        let start=max(boards.map(\.floor).max() ?? 0,newest>keep ? newest-keep:0)
        guard boards.allSatisfy({$0.written>=start}) else {throw Self.invalid}
        for (i,board) in boards.enumerated() {
            let count=capacityMiB+1,previous=board.banks
            let last=Int((board.written+UInt64(Bank.size-1))/UInt64(Bank.size))
            var remapped=Array(repeating:previous[0],count:count)
            for k in 0..<count {
                let number=last-1-k
                remapped[(number+count)%count] = k<previous.count
                    ? previous[(number+previous.count)%previous.count] : added[i][k-previous.count]
            }
            var cursor=start
            while cursor<board.written {
                let src=Int(cursor%UInt64(old)),dst=Int(cursor%UInt64(n))
                let length=min(old-src,n-dst,Int(board.written-cursor))
                (indexes[i]+dst/Self.tile).update(from:board.tiles+src/Self.tile,count:length/Self.tile)
                cursor+=UInt64(length)
            }
            retired.append(previous)
            board.banks=remapped
            swap(&board.tiles,&indexes[i])
            board.limit=n
            board.floor=start
        }
        commit()
    }

    func finalProgress() -> Progress {
        lock.withLock {closing=true;return metrics()}
    }

    private var requestedPFI=false
    private var routedPFI=false
    func setCalibration(_ on:Bool) {
        controlLock.lock();defer {controlLock.unlock()}
        requestedPFI=on
    }
    var calibrationActive:Bool {
        controlLock.lock();defer {controlLock.unlock()}
        return routedPFI
    }
    // Only the reader thread touches the control mapping.
    func updateCalibration(_ page:UnsafeMutablePointer<PXIeRingControl>) {
        controlLock.lock();defer {controlLock.unlock()}
        PXIeCalibrationRequest(page,requestedPFI ? 1:0)
        routedPFI=PXIeCalibrationActive(page)==1
    }
    func requestStop() {controlLock.withLock {stopping=true}}
    var stopRequested:Bool {controlLock.withLock {stopping}}
    func discard() {lock.lock();failed=true;ended=nil;lock.unlock()}
    var receipt:RollingReceipt? {lock.lock();defer {lock.unlock()};return ended}

    private func metrics()->Progress {
        Progress(bytes:written,retained:Int(min(written-floor,UInt64(limit))),capacity:limit,
                 frames:frameCount,highWater:high,backlog:backlog,elapsedUS:lastUS,stopping:stopRequested,sampledInput:sampledInput)
    }
    var progress:Progress {lock.lock();defer {lock.unlock()};return metrics()}
    fileprivate enum Poll {case busy,invalid,current(Progress)}
    fileprivate func displayProgress()->Poll {
        guard lock.try() else {return .busy}
        defer {lock.unlock()}
        return failed ? .invalid:.current(metrics())
    }

    private func copy(_ data:Data,at start:UInt64) {
        data.withUnsafeBytes { (input:UnsafeRawBufferPointer) in
            guard let src=input.baseAddress else {return}
            var source=0
            while source<data.count {
                let offset=Int(start)+source
                let bank=banks[(offset/Bank.size)%banks.count]
                let within=offset%Bank.size
                let n=min(data.count-source,Bank.size-within)
                let address=bank.bytes.advanced(by:within)
                address.copyMemory(from:src.advanced(by:source),byteCount:n)
                let words=address.assumingMemoryBound(to:Int16.self),dst=tiles+(offset%limit)/Self.tile
                if let input=sampledInput {
                    PXIeSingleEnvelopeWidth(words,dst,UInt32(n/Self.tile),UInt32(Self.tile/2),UInt32(input))
                } else {PXIeRollingEnvelope(words,dst,UInt32(n/Self.tile))}
                source+=n
            }
        }
    }

    // Host observation times, never sample timestamps.
    private var firstAck:UInt64=0,lastAck:UInt64=0
    var ackTimes:(first:UInt64,last:UInt64) {lock.withLock {(firstAck,lastAck)}}

    /// Called while the slot is owned by this reader. An unsuccessful ACK
    /// invalidates the whole run before any consumer can see the new bytes.
    func append(_ data:Data,tail:Data,at start:UInt64,frames:Int,highWater:Int,us:UInt64,
                backlog:RollingBacklog?=nil,acknowledge:()->Bool) throws {
        let count=data.count+tail.count
        lock.lock()
        defer {lock.unlock()}
        guard ended==nil,!failed,start==written,count>0,count<=limit,
              data.count%Self.tile==0,tail.count%Self.tile==0,
              UInt64(count)<=UInt64.max-written,frames>frameCount,us>lastUS,
              (1...PXIeBulkSlots).contains(highWater) else {throw Self.invalid}
        copy(tail,at:start)
        copy(data,at:start+UInt64(tail.count))
        guard acknowledge() else {failed=true;throw Self.invalid}
        lastAck=DispatchTime.now().uptimeNanoseconds
        if written==0 {firstAck=lastAck}
        written+=UInt64(count)
        frameCount=frames
        high=max(high,highWater)
        self.backlog=backlog
        lastUS=us
    }

    /// Fill a private ring from a verified archive in bounded chunks. No
    /// service, DMA reader or live session is created. The loader must
    /// return complete tiles and finish the digest check before returning.
    static func restore(_ r:RollingReceipt,scales:[CenteredLevels.Scale]?=nil,load:(_ write:(Data)throws->Void)throws->Void) throws -> RollingMemory {
        try r.validateForReplay()
        let memory=try RollingMemory(rate:r.rate,capacityMiB:r.capacityBytes>>20,sampledInput:r.sampledInput)
        if let scales {
            try memory.installPreview(.init(card:r.card,registryID:r.registryID,version:r.version,round:r.round,scales:scales))
        }
        var cursor=r.droppedFromHistory
        try load { block in
            guard !block.isEmpty,block.count%Self.tile==0,UInt64(block.count)<=r.acquiredBytes-cursor
            else {throw invalid}
            memory.copy(block,at:cursor)
            cursor+=UInt64(block.count)
        }
        guard cursor==r.acquiredBytes else {throw invalid}
        memory.written=cursor
        memory.floor=r.resizeFloor ?? 0
        memory.frameCount=r.frames
        memory.high=r.peakOutstanding
        memory.backlog=r.backlog
        memory.lastUS=r.elapsedUS
        memory.requestStop()
        try memory.seal(r)
        return memory
    }

    func seal(_ receipt:RollingReceipt) throws {
        lock.lock()
        defer {lock.unlock()}
        guard !failed,ended==nil,receipt.restored,receipt.rate==rate,receipt.sampledInput==sampledInput,receipt.acquiredBytes==written,
              receipt.retainedBytes==metrics().retained,receipt.firstGroup==metrics().groups.lowerBound,
              receipt.capacityBytes==limit,receipt.frames==frameCount,frameCount>0,
              receipt.backlog==backlog,preview?.matches(receipt) != false else {throw Self.invalid}
        ended=receipt
    }

    /// A UI poll can miss a refresh. It never delays an ACK waiting for
    /// a render queue or drops samples when the main thread is busy.
    func view(columns:Int,latestGroups:Int?=nil,shared:Progress?=nil,skipTiles:Int=0) -> View? {
        guard columns>0,columns<=8192,!previewBacklogged,lock.try() else {return nil}
        defer {lock.unlock()}
        guard !failed,written>0 else {return nil}
        let p=shared ?? metrics(),maxTiles=p.retained/Self.tile
        guard sampledInput==p.sampledInput,maxTiles>0,p.bytes<=written,p.retained<=limit,p.bytes%UInt64(Self.tile)==0 else {return nil}
        let groupsPerTile=Self.tile/8
        guard skipTiles>=0,skipTiles<maxTiles else {return nil}
        let available=maxTiles-skipTiles
        let n=latestGroups.map {max(1,min($0/groupsPerTile,available))} ?? available
        let end=p.bytes-UInt64(skipTiles*Self.tile)
        let from=end-UInt64(n*Self.tile),start=Int(from%UInt64(limit))/Self.tile
        guard from>=metrics().groups.lowerBound*8 else {return nil}
        let size=min(n,columns)
        var bins=[PXIeRollingTile](repeating:PXIeRollingTile(),count:size)
        bins.withUnsafeMutableBufferPointer {
            PXIeRollingReduce(tiles,UInt32(limit/Self.tile),UInt32(start),UInt32(n),$0.baseAddress,UInt32(size))
        }
        let stride=UInt64(bytesPerSample)
        return View(progress:p,firstSample:from/stride,endSample:end/stride,columns:bins,detail:nil,crossing:nil,preview:preview)
    }

    /// Copy at most 512 KiB under the reader lock. Search and rendering
    /// happen on the private copy after the DMA reader can make progress.
    func detailView(_ request:RollingDetail,shared:Progress?=nil,at sample:UInt64?=nil) -> View? {
        guard !previewBacklogged,request.valid,sample==nil || (request.edge == .free && request.startGroup==nil),
              lock.try() else {return nil}
        let p:Progress, start:UInt64, snapshot:Data, scale:Preview?
        do {
            defer {lock.unlock()}
            p=shared ?? metrics()
            guard !failed,p.sampledInput==sampledInput,p.samples>=request.samples,p.bytes<=written,
                  sampledInput==nil || request.edge == .free || sampledInput==request.edge.input else {return nil}
            let count=request.edge == .free ? request.samples:min(RollingDetail.scanLimit,p.samples)
            if let sample {
                guard sample>=p.firstSample,sample<=p.endSample-UInt64(count) else {return nil}
                start=sample
            } else if let pin=request.startGroup {
                guard pin>=p.groups.lowerBound,pin<=p.groups.upperBound-UInt64(count/samplesPerGroup) else {return nil}
                start=pin*UInt64(samplesPerGroup)
            } else {
                start=p.endSample-UInt64(count)
            }
            guard start>=metrics().firstSample else {return nil}
            scale=preview
            snapshot=copyOut(startByte:start*UInt64(bytesPerSample),count:count*bytesPerSample)
        }
        var result=request.render(snapshot,begin:start,progress:p)
        result.preview=scale
        return result
    }

    private func copyOut(startByte:UInt64,count n:Int) -> Data {
        var data=Data(count:n)
        data.withUnsafeMutableBytes { (dst:UnsafeMutableRawBufferPointer) in
            var done=0
            while done<n {
                let offset=Int(startByte)+done,within=offset%Bank.size
                let count=min(n-done,Bank.size-within)
                let bank=banks[(offset/Bank.size)%banks.count]
                (dst.baseAddress!+done).copyMemory(from:bank.bytes+within,byteCount:count)
                done+=count
            }
        }
        return data
    }

    /// A preview may skip a frame if DMA owns the ring. Recheck the range
    /// under the lock because it may have wrapped since the progress poll.
    func analysisCopy(_ range:Range<UInt64>,waitForWriter:Bool=false) -> (Data,Preview?)? {
        guard !range.isEmpty, range.upperBound-range.lowerBound<=16384 else {return nil}
        // A multi-chunk background search can span many DMA completions.
        // Wait for a busy writer between chunks, then revalidate the range.
        if waitForWriter {lock.lock()} else if !lock.try() {return nil}
        defer {lock.unlock()}
        let kept=metrics().groups
        guard !failed,range.lowerBound>=kept.lowerBound,range.upperBound<=kept.upperBound else {return nil}
        return (copyOut(startByte:range.lowerBound*8,count:Int(range.upperBound-range.lowerBound)*8),preview)
    }

    // Absolute tile indices. Copy short runs, oldest first, so a wrap can
    // invalidate a request but can never mix generations in one result.
    func historyTiles(_ range:Range<UInt64>) -> [PXIeRollingTile]? {
        let size=UInt64(Self.tile),slots=capacity/Self.tile
        guard !range.isEmpty,range.count<=slots else {return nil}
        var result=[PXIeRollingTile]()
        result.reserveCapacity(range.count)
        var cursor=range.lowerBound
        while cursor<range.upperBound {
            let start=Int(cursor%UInt64(slots))
            let n=min(4096,slots-start,Int(range.upperBound-cursor))
            lock.lock()
            let valid = !failed && limit/Self.tile==slots && range.upperBound<=written/size &&
                cursor >= (written-UInt64(metrics().retained))/size
            if valid {result.append(contentsOf:UnsafeBufferPointer(start:tiles+start,count:n))}
            lock.unlock()
            guard valid else {return nil}
            cursor+=UInt64(n)
        }
        return result
    }

    /// Stale selections are rejected. Group numbers are absolute from ARM,
    /// even when the current oldest group falls in the middle of an ADC page.
    func read(_ range:Range<UInt64>) throws -> Data {
        lock.lock()
        defer {lock.unlock()}
        let kept=metrics().groups
        guard !failed,!range.isEmpty,range.lowerBound>=kept.lowerBound,range.upperBound<=kept.upperBound,
              range.upperBound-range.lowerBound<=UInt64(ended==nil ? 131072:1048576) else {throw Self.invalid}
        return copyOut(startByte:range.lowerBound*8,count:Int(range.upperBound-range.lowerBound)*8)
    }
}

/// The scope view and its time axis are one immutable snapshot. A display
/// hold pins only the displayed points. Counters keep following acquisition
/// and reveal when the raw samples under a held trace have been overwritten.
struct RollingDisplay {
    private var source:ObjectIdentifier?
    private var peer:ObjectIdentifier?
    private var division=1
    // Associates asynchronous analysis with exactly one immutable window.
    // A held trace stays valid while progress and eviction counters advance.
    private(set) var rate:RollingRate?
    private(set) var revision:UInt64=0
    private(set) var trace:RollingMemory.View? { didSet {revision &+= 1} }
    private(set) var progress:RollingMemory.Progress?

    var overwritten:UInt64 {
        guard let trace,let progress else {return 0}
        let first=trace.firstSample
        let stop=min(progress.firstSample,trace.endSample)
        return stop>first ? (stop-first)*UInt64(progress.bytesPerSample):0
    }

    /// Return false if there was no display change. Never wait on an
    /// in-flight DMA copy and never retain a pointer to a mutable slot.
    @discardableResult mutating func poll(_ memory:RollingMemory?,hold:Bool,division:Int,
                                           columns:Int=1440,detail:RollingDetail?=nil,
                                           companion:RollingMemory?=nil,triggerOnB:Bool=false) -> Bool {
        let id=memory.map(ObjectIdentifier.init),peerID=companion.map(ObjectIdentifier.init)
        let changed=source != id || peer != peerID
        if changed {
            source=id
            rate=memory?.rate
            peer=peerID
            trace=nil
            progress=nil
        }
        guard let memory else {return changed}
        var result=memory.displayProgress()
        if let companion,case .current(let current)=result {
            switch companion.displayProgress() {
            case .busy:return changed
            case .invalid:result = .invalid
            case .current(let second):
                guard memory !== companion,memory.rate==companion.rate,
                      let status=current.intersection(second) else {return changed}
                result = .current(status)
            }
        }
        switch result {
        case .busy:return changed
        case .invalid:
            let populated=trace != nil || progress != nil
            trace=nil
            progress=nil
            return populated || changed
        case .current(let status):
            if hold && trace != nil {
                if status.bytes==progress?.bytes,status.retained==progress?.retained,status.capacity==progress?.capacity {return changed}
                progress=status
                return true
            }
            let steps=[1,4,16,64].contains(division) ? division:1
            let fromB=triggerOnB && companion != nil && detail != nil && detail?.edge != .free
            if self.division==steps && status.bytes==trace?.progress.bytes &&
               status.retained==trace?.progress.retained && status.capacity==trace?.progress.capacity && detail==trace?.detail &&
               trace?.triggerOnB==fromB {return changed}
            let n=steps>1 ? memory.capacity/(8*steps):nil
            let lead=fromB ? (companion ?? memory):memory
            let shared=companion==nil ? nil:status
            let value:RollingMemory.View?
            if let detail {value=lead.detailView(detail,shared:shared)}
            else {value=lead.view(columns:columns,latestGroups:n,shared:shared)}
            guard var sample=value else {return changed}
            if let companion {
                let mirror=fromB ? memory:companion
                let other:RollingMemory.View?
                if let detail {
                    // A threshold can select an odd sample. Reusing the
                    // containing two-sample group would shift one trace.
                    other=mirror.detailView(.init(samples:detail.samples),shared:shared,at:sample.firstSample)
                } else {other=mirror.view(columns:columns,latestGroups:n,shared:shared)}
                guard let other,sample.firstSample==other.firstSample,sample.endSample==other.endSample,
                      sample.columns.count==other.columns.count else {return changed}
                sample=RollingMemory.View(progress:status,firstSample:sample.firstSample,endSample:sample.endSample,
                              columns:fromB ? other.columns:sample.columns,detail:detail,crossing:sample.crossing,
                              other:fromB ? sample.columns:other.columns,triggerOnB:fromB,
                              preview:fromB ? other.preview:sample.preview,
                              peerPreview:fromB ? sample.preview:other.preview)
            }
            self.division=steps
            trace=sample
            progress=sample.progress
            return true
        }
    }
}
