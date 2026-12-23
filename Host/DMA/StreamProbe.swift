import Foundation
import CryptoKit

/// Checks a recorded rectangular response. No route selection, hardware
/// access, voltage conversion or assumption about physical jack numbering.
struct StreamProbe: Encodable, Equatable, Sendable {
    enum Reason: String, Encodable, Sendable {
        case separation="insufficient_level_separation"
        case plateau="unstable_plateaus"
        case clipping="possible_clipping"
        case few="too_few_cycles"
        case partial="partial_activity"
        case period="period_out_of_range"
        case duty="duty_out_of_range"
    }

    struct Lane: Encodable, Equatable, Sendable {
        let lane,groups,lowQuartileCode,highQuartileCode,railSamples,completeCycles:Int
        let plateauFraction:Double
        let firstRisingGroup,lastRisingGroup:Int?
        let meanPeriodGroups,nominalHz,dutyFraction,worstPeriodErrorGroups,worstWidthErrorGroups:Double?
        let reasons:[Reason]
        var candidate:Bool {reasons.isEmpty}

        // Explicit nulls keep the JSON interoperable with probe_response.py.
        enum Keys:String,CodingKey {
            case lane,candidate,reasons,groups,lowQuartileCode,highQuartileCode,railSamples,completeCycles
            case plateauFraction,firstRisingGroup,lastRisingGroup,meanPeriodGroups,nominalHz
            case dutyFraction,worstPeriodErrorGroups,worstWidthErrorGroups
        }
        func encode(to encoder:Encoder) throws {
            var c=encoder.container(keyedBy:Keys.self)
            try c.encode(lane,forKey:.lane)
            try c.encode(candidate,forKey:.candidate)
            try c.encode(reasons,forKey:.reasons)
            try c.encode(groups,forKey:.groups)
            try c.encode(lowQuartileCode,forKey:.lowQuartileCode)
            try c.encode(highQuartileCode,forKey:.highQuartileCode)
            try c.encode(railSamples,forKey:.railSamples)
            try c.encode(completeCycles,forKey:.completeCycles)
            try c.encode(plateauFraction,forKey:.plateauFraction)
            try c.encode(firstRisingGroup,forKey:.firstRisingGroup)
            try c.encode(lastRisingGroup,forKey:.lastRisingGroup)
            try c.encode(meanPeriodGroups,forKey:.meanPeriodGroups)
            try c.encode(nominalHz,forKey:.nominalHz)
            try c.encode(dutyFraction,forKey:.dutyFraction)
            try c.encode(worstPeriodErrorGroups,forKey:.worstPeriodErrorGroups)
            try c.encode(worstWidthErrorGroups,forKey:.worstWidthErrorGroups)
        }
    }

    let groups:Int
    let nominalGroupPeriodUS,nominalPeriodGroups:Double
    let retainedSHA256:String
    let candidateLanes:[Int]
    let lanes:[Lane]

    private struct Detector {
        let low,high,tolerance,negative,positive:Int
        let nominal:Double
        var state:Bool?
        var first:Int?,last:Int?,fall=0
        var groups=0,clipped=0,plateau=0,cycles=0,highTime=0,duration=0
        var worstPeriod=0.0,worstWidth=0.0

        init(histogram:ArraySlice<Int>,count:Int,nominal:Double) throws {
            // The ADC has exactly 1024 possible codes. Select the same two
            // zero-based ranks as a full sort without allocating lane arrays.
            var cumulative=0,lo:Int?,hi:Int?
            for (i,hits) in histogram.enumerated() {
                cumulative+=hits
                if lo==nil && cumulative>count/4 {lo=i-512}
                if cumulative>3*count/4 {hi=i-512;break}
            }
            guard let lo,let hi else {throw StreamProbe.invalid}
            low=lo
            high=hi
            let span=high-low
            tolerance=max(3,span*12/100)
            negative=low+span*35/100
            positive=high-span*35/100
            self.nominal=nominal
        }

        @inline(__always) mutating func consume(_ code:Int) {
            let i=groups
            groups+=1
            if code == -512 || code==511 {clipped+=1}
            if abs(code-low)<=tolerance || abs(code-high)<=tolerance {plateau+=1}
            guard high-low>=16 else {return}
            if state != true && code>=positive {
                if state==false {
                    if let last {
                        let period=i-last, width=fall-last
                        cycles+=1
                        duration+=period
                        highTime+=width
                        worstPeriod=max(worstPeriod,abs(Double(period)-nominal))
                        worstWidth=max(worstWidth,abs(Double(width)-Double(period)/2))
                    } else {first=i}
                    last=i
                }
                state=true
            } else if state != false && code<=negative {
                fall=i
                state=false
            }
        }

        func result(_ index:Int)->Lane {
            let mean=cycles>0 ? Double(duration)/Double(cycles):nil
            let duty=duration>0 ? Double(highTime)/Double(duration):nil
            var reasons=[Reason]()
            if high-low<16 {reasons.append(.separation)}
            if plateau*10<9*groups {reasons.append(.plateau)}
            if clipped*500>groups {reasons.append(.clipping)}
            if cycles<8 {reasons.append(.few)}
            if Double(duration)+2*nominal<Double(groups) {reasons.append(.partial)}
            if let mean,let duty {
                if abs(mean-nominal)>nominal*0.01 || worstPeriod>nominal*0.05 {reasons.append(.period)}
                if !(0.45...0.55).contains(duty) || worstWidth>nominal*0.08 {reasons.append(.duty)}
            }
            return Lane(lane:index,groups:groups,lowQuartileCode:low,highQuartileCode:high,
                        railSamples:clipped,completeCycles:cycles,plateauFraction:Double(plateau)/Double(groups),
                        firstRisingGroup:first,lastRisingGroup:last,meanPeriodGroups:mean,
                        nominalHz:mean.map {1000*nominal/$0},dutyFraction:duty,
                        worstPeriodErrorGroups:cycles>0 ? worstPeriod:nil,
                        worstWidthErrorGroups:cycles>0 ? worstWidth:nil,reasons:reasons)
        }
    }

    /// Buffer at most the first 32 nominal periods, never a whole long run.
    /// No edge state is reset at a window, page or slot rollover.
    struct Builder {
        let expected,periodNS,seedCount,maxBlock:Int
        let nominal:Double
        private var seed=Data()
        private var hash=SHA256()
        private var detectors=[Detector]()
        private var groups=0
        private var failed=false

        init(groups:Int,periodNS:Int,bulk:BulkRate?=nil) throws {
            // The same divider is available with different transfer sizes.
            // A recording carries its exact selector. Bare test input uses the original size.
            if let rate=bulk ?? BulkRate.allCases.first(where:{$0.turns && $0.periodNS==periodNS}) {
                guard rate.periodNS==periodNS else {throw StreamProbe.invalid}
                let layout=RingLayout(bulk:rate)
                guard (1...layout.logicalLimit(rate.seconds)*(PXIeStreamBlockBytes/8)).contains(groups)
                else {throw StreamProbe.invalid}
                maxBlock=layout.block
            } else {
                guard (1...180_000_000).contains(groups),[400,600,1000,2000,4000,5000,10000].contains(periodNS)
                else {throw StreamProbe.invalid}
                maxBlock=periodNS==400 ? 2*PXIeStreamBlockBytes:PXIeStreamBlockBytes
            }
            expected=groups
            self.periodNS=periodNS
            nominal=1_000_000.0/Double(periodNS)
            seedCount=min(groups,(32_000_000+periodNS-1)/periodNS)
            seed.reserveCapacity(seedCount*8)
        }

        mutating func append(_ block:Data) throws {
            guard !failed else {throw StreamProbe.invalid}
            failed=true
            guard !block.isEmpty,block.count<=maxBlock,block.count%8==0,
                  groups+block.count/8<=expected else {throw StreamProbe.invalid}
            hash.update(data:block)
            groups+=block.count/8
            let start=block.startIndex
            var offset=0
            if detectors.isEmpty {
                offset=min(seedCount*8-seed.count,block.count)
                seed.append(block.prefix(offset))
                if seed.count==seedCount*8 {
                    let stored=seed
                    var bins=Array(repeating:0,count:4*1024)
                    try stored.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                        for j in stride(from:0,to:p.count,by:8) {
                            if j%131072==0 {try Task.checkCancellation()}
                            let row=UInt64(littleEndian:p.loadUnaligned(fromByteOffset:j,as:UInt64.self))
                            guard row & 0x003f003f003f003f == 0 else {throw StreamProbe.invalid}
                            for lane in 0..<4 {
                                let code=Int16(truncatingIfNeeded:row>>(lane*16))>>6
                                bins[lane*1024+Int(code)+512]+=1
                            }
                        }
                    }
                    for k in 0..<4 {
                        detectors.append(try Detector(histogram:bins[(k*1024)..<((k+1)*1024)],
                                                  count:seedCount,nominal:nominal))
                    }
                    seed=Data()
                    try scan(stored)
                }
            }
            if offset<block.count {try scan(block[(start+offset)...])}
            failed=false
        }

        private mutating func scan(_ block:Data) throws {
            var a=detectors[0],b=detectors[1],c=detectors[2],d=detectors[3]
            try block.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
                for j in stride(from:0,to:p.count,by:8) {
                    if j%131072==0 {try Task.checkCancellation()}
                    let row=UInt64(littleEndian:p.loadUnaligned(fromByteOffset:j,as:UInt64.self))
                    guard row & 0x003f003f003f003f == 0 else {throw StreamProbe.invalid}
                    a.consume(Int(Int16(truncatingIfNeeded:row)>>6))
                    b.consume(Int(Int16(truncatingIfNeeded:row>>16)>>6))
                    c.consume(Int(Int16(truncatingIfNeeded:row>>32)>>6))
                    d.consume(Int(Int16(truncatingIfNeeded:row>>48)>>6))
                }
            }
            detectors[0]=a
            detectors[1]=b
            detectors[2]=c
            detectors[3]=d
        }

        func finish()->StreamProbe? {
            guard !failed,groups==expected,seed.isEmpty,detectors.count==4,
                  detectors.allSatisfy({$0.groups==expected}) else {return nil}
            let rows=detectors.enumerated().map {$0.element.result($0.offset)}
            let digest=hash.finalize().map {String(format:"%02x",$0)}.joined()
            return StreamProbe(groups:groups,nominalGroupPeriodUS:Double(periodNS)/1000,
                nominalPeriodGroups:nominal,retainedSHA256:digest,
                candidateLanes:rows.filter(\.candidate).map(\.lane),lanes:rows)
        }
    }

    static var invalid:ScopeError {ScopeError("Square-wave analysis requires a complete, unmodified stream file")}

    static func measure(_ file:RingFile,progress:((_ checkedGroups:Int,_ totalGroups:Int)throws->Void)?=nil) throws -> Self {
        var checked=0
        var builder=try Builder(groups:file.report.groups,periodNS:file.report.periodNS,bulk:file.report.layout.bulk)
        try file.visitRetained { data in
            try Task.checkCancellation()
            try builder.append(data)
            checked+=data.count/8
            try progress?(checked,file.report.groups)
        }
        guard checked==file.report.groups,let value=builder.finish() else {throw invalid}
        return value
    }

    func csv(card:String)->String {
        let head="card,lane,matching_1kHz,groups,nominal_group_ns,low_q_code,high_q_code,rail_samples,plateau_fraction,complete_cycles,first_rise,last_rise,mean_period_groups,nominal_hz,duty_fraction,worst_period_error_groups,worst_width_error_groups,reasons,retained_sha256,calibrated,source_verified,timebase_verified,physical_channels_verified,synchronized"
        let tag=card=="A" || card=="B" ? card:""
        func text<T>(_ value:T?) -> String { value.map {String(describing:$0)} ?? "" }
        let rows=lanes.map { lane -> String in
            var row=[tag,String(lane.lane),lane.candidate ? "true":"false",String(lane.groups)]
            row += [String(Int((nominalGroupPeriodUS*1000).rounded())),String(lane.lowQuartileCode),
                    String(lane.highQuartileCode),String(lane.railSamples),String(lane.plateauFraction),
                    String(lane.completeCycles),text(lane.firstRisingGroup),text(lane.lastRisingGroup)]
            row += [text(lane.meanPeriodGroups),text(lane.nominalHz),text(lane.dutyFraction),
                    text(lane.worstPeriodErrorGroups),text(lane.worstWidthErrorGroups)]
            row += [lane.reasons.map(\.rawValue).joined(separator:"|"),retainedSHA256,
                    "false","false","false","false","false"]
            return row.joined(separator:",")
        }
        return ([head]+rows+[""]).joined(separator:"\n")
    }

    struct Report:Encodable {
        let probeVersion:Int
        let source:String
        let referenceHz=1000
        let physicalChannelsVerified=false,calibrated=false,timebaseVerified=false
        let sourceVerified=false,synchronized=false
        let cards:[String:StreamProbe]
    }

    static func read(_ url:URL) throws -> Report {
        if url.lastPathComponent==DuoRecording.filename {
            let pair=try DuoRecording.open(url)
            let a=try measure(pair.a), b=try measure(pair.b)
            guard try boundedFile(url,maxMiB:1)==DuoRecording.bytes(pair.index) else {throw invalid}
            return Report(probeVersion:pair.a.report.probeVersion,source:pair.a.report.origin,cards:["A":a,"B":b])
        }
        let file=try RingFile.open(url)
        return Report(probeVersion:file.report.probeVersion,source:file.report.origin,
                      cards:[file.report.card:try measure(file)])
    }
}

extension StreamProbe {
    /// Three disjoint 50 ms windows measured on the nominal group clock.
    /// Keep quiet ADC columns in the result, including any clipped inputs.
    struct Burst:Encodable,Equatable,Sendable {
        let trigger:PFI1Burst
        let startGroups:[Int]
        let before,active,after:StreamProbe
        let matchedLanes:[Int]
        let timebaseVerified=false
        let voltageVerified=false
        let inputMappingVerified=false

        static func windows(_ trigger:PFI1Burst) throws -> [Range<Int>] {
            guard trigger.valid else {throw StreamProbe.invalid}
            return [trigger.startUS-60000,trigger.startUS+7000,trigger.stopUS+10000].map {
                let start=($0*5+1)/2
                return start..<(start+125000)
            }
        }
        static func scan(_ trigger:PFI1Burst,groups:Int,
                         visit:(_ take:(Data)throws->Void)throws->Void) throws -> Self {
            let regions=try windows(trigger)
            guard groups>=regions[2].upperBound,groups<=PXIeRingOneCount*PXIeStreamBlockBytes/8
            else {throw StreamProbe.invalid}
            var audit=try regions.map {try Builder(groups:$0.count,periodNS:400)}
            var cursor=0
            try visit { block in
                guard !block.isEmpty,block.count%8==0,block.count<=PXIeStreamBlockBytes,
                      block.count/8<=groups-cursor else {throw StreamProbe.invalid}
                let end=cursor+block.count/8
                for i in regions.indices {
                    let a=max(cursor,regions[i].lowerBound),b=min(end,regions[i].upperBound)
                    if b>a {
                        let lo=block.startIndex+8*(a-cursor),hi=block.startIndex+8*(b-cursor)
                        try audit[i].append(block[lo..<hi])
                    }
                }
                cursor=end
            }
            guard cursor==groups,let pre=audit[0].finish(),let signal=audit[1].finish(),
                  let post=audit[2].finish() else {throw StreamProbe.invalid}
            let hits=signal.candidateLanes.filter { k in
                let on=signal.lanes[k],delta=on.highQuartileCode-on.lowQuartileCode
                return on.completeCycles>=45 && [pre.lanes[k],post.lanes[k]].allSatisfy {
                    !$0.candidate && $0.highQuartileCode-$0.lowQuartileCode<16 &&
                    $0.railSamples==0 && abs($0.lowQuartileCode-on.lowQuartileCode)<=max(8,delta/10)
                }
            }
            return Self(trigger:trigger,startGroups:regions.map(\.lowerBound),
                        before:pre,active:signal,after:post,matchedLanes:hits)
        }
        static func measure(_ file:RingFile,progress:((_ checked:Int,_ total:Int)throws->Void)?=nil) throws -> Self {
            let r=file.report
            guard let pulse=r.front?.pfi1,r.checkedInputClock,r.seconds==1,
                  r.layout == .ordinary,r.periodNS==400,pulse.round==r.round,
                  pulse.matches(r.front?.fields["RingFrontKey"],version:r.probeVersion) else {throw StreamProbe.invalid}
            var read=0
            return try scan(pulse,groups:r.groups) { take in
                try file.visitRetained { bytes in
                    try Task.checkCancellation()
                    try take(bytes)
                    read+=bytes.count/8
                    try progress?(read,r.groups)
                }
            }
        }
    }
}
