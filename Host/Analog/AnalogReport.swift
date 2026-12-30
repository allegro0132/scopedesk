import Foundation

enum AnalogTest: String, Codable, CaseIterable {
    case front, edge

    var page: Int { self == .front ? PXIeAnalogPage : PXIeEdgeTrace }
    var byteCount: Int { self == .front ? PXIeAnalogBytes : PXIeEdgeBytes }
    func selector(start: Bool) -> Int {
        self == .front ? (start ? PXIeAnalogStart : PXIeAnalogQuery) :
                         (start ? PXIeEdgeStart : PXIeEdgeQuery)
    }
    func command(_ card: String) -> String { rawValue + "-test-" + card.lowercased() + "-once" }
    var cacheCommand: String { rawValue + "-test-cache" }

    /// The signed host and ScopeDesk both inspect the entire pair. A partial
    /// or malformed completion cannot grant permission for the next step.
    static func next(_ pair: [[String:Int]]) -> (AnalogTest,String)? {
        let next=afterChecks(pair)
        if next?.0 == .edge && pair.contains(where:{$0["AnalogSweep"] != nil}) {return nil}
        return next
    }

    static func bothPrepared(_ pair:[[String:Int]])->Bool {
        guard let (kind,card)=afterChecks(pair),kind == .edge,card=="A" else {return false}
        return !pair.contains { row in
            row.keys.contains { key in ["Edge","Sense","Input","Manual"].contains(where:key.hasPrefix) }
        }
    }

    private static func afterChecks(_ pair: [[String:Int]]) -> (AnalogTest,String)? {
        guard pair.count == 2 else { return nil }
        for p in pair {
            guard p["CalReady"] == 1, p["CalRestored"] == 1, p["CalMatched"] == 63,
                  p["Recheck"] == 2, p["RecheckRestored"] == 1, p["PCICommand"] == 0,
                  !p.contains(where: { ($0.key.hasSuffix("Failure") || $0.key.hasSuffix("Retained")) && $0.value != 0 }),
                  !p.keys.contains(where: { k in
                      p.hasLiveActivity(k) || ["Preview","Response","Record","Cross","Stream","Ring","Depth","Listen","Events","Fast","Joint","Sense","Tick","Comparator"].contains(where:k.hasPrefix)
                  }) else { return nil }
        }
        var next: (AnalogTest,String)?
        for test in allCases {
            for (i,p) in pair.enumerated() {
                let name = i == 0 ? "A" : "B"
                let prefix = test == .front ? "Analog" : "Edge"
                guard p.keys.contains(where: { $0.hasPrefix(prefix) }) else {
                    if next == nil { next = (test,name) }
                    continue
                }
                guard next == nil, test.qualified(p, index:i) else { return nil }
            }
        }
        return next
    }

    func qualified(_ p: [String:Int], index: Int, choice:FullTriggerChoice?=nil,
                   checkpoints:Int=PXIeEdgeCheckpoints) -> Bool {
        switch self {
        case .front:
            if let version=p["ProbeVersion"], version>=100,
               TomicFrontPreset(snapshot:p)==nil {
                return false
            }
            guard p["AnalogReady"] == 1, p["AnalogStage"] == 6, p["AnalogFailure"] == 0,
                  p["AnalogFlags"] == 0x4003, p["AnalogFrames"] == 7, p["AnalogReturned"] == 1,
                  let a = p["AnalogMask0"], let b = p["AnalogMask1"] else { return false }
            return (1...15).contains(a) && (1...15).contains(b) && a & b == 0 &&
                a.nonzeroBitCount == b.nonzeroBitCount
        case .edge:
            var requested=choice
            if let key=p["EdgeChoice"] {
                guard let selected=FullTriggerChoice(key:key),choice==nil || selected==choice else {return false}
                if let version=p["ProbeVersion"] {
                    guard version>=249,p["EdgeDMAReady"]==1,
                          let preset=TomicFrontPreset(snapshot:p),!preset.split,
                          selected.allowed(rangeMV:preset.rangeMV) else {return false}
                }
                requested=selected
            } else if p["ProbeVersion",default:0]>=249 && p["EdgeDMAReady"] != nil {return false}
            return p["EdgeReady"] == 1 && p["EdgeFailure"] == 0 && p["EdgeStage"] == 10 &&
                p["EdgeFlags"] == 0x7fff && p["EdgePoints"] == checkpoints && p["EdgeInput"] == (requested?.input ?? index) &&
                p["EdgeRising"] == (requested.map { $0.rising ? 1:0 } ?? (1-index)) && p["EdgeReturned"] == 1
        }
    }
}

struct AnalogReport: Codable, Equatable {
    let test: AnalogTest
    let card, registryID, tableSHA256: String
    let meta: [UInt64]
    let payload: Data
    let sha256: String
    let passed: Bool

    init(test: AnalogTest, profile: TomicProfile, meta: [UInt64], words: [UInt64],
         replayPaired:Bool=false) throws {
        guard meta.count == 16, meta[0] == profile.api,
              !replayPaired ? meta[0]==UInt64(PXIeStampAPI) :
                  (test == .edge && (0x51600065...UInt64(PXIeStampAPI)).contains(meta[0])),
              meta[1] != 0,
              "0x" + String(meta[1],radix:16) == profile.registryID,
              words.count == test.byteCount/8 else { throw ScopeError("Invalid analog test response.") }
        self.test = test
        card = profile.card
        registryID = profile.registryID
        tableSHA256 = profile.sha256
        self.meta = meta
        payload = words.withUnsafeBytes { Data($0) }
        sha256 = CalibrationReport.digest(payload)
        passed = meta[2] & 0xffff_ffff == 0
    }
    private func lo(_ i: Int) -> Int { Int(UInt32(truncatingIfNeeded:meta[i])) }
    private func hi(_ i: Int) -> Int { Int(meta[i]>>32) }
    private func half(_ i: Int,_ j: Int) -> Int { Int((meta[i]>>(16*j))&65535) }
    var stage: Int { meta.count == 16 ? hi(2) : -1 }
    var failure: Int { meta.count == 16 ? lo(2) : -1 }

    // Upper half of the serial command count. Before v100 all 32 bits
    // held the count and only 1 Vpp was possible.
    var preset:TomicFrontPreset? {
        guard meta.count==16 else {return nil}
        guard let value=TomicFrontPreset(encoded:UInt64(half(test == .front ? 5:6,3)),api:meta[0]),
              test == .front || !value.split else {return nil}
        return value
    }
    var rangeMV:Int? {preset?.rangeMV}
    var bandMHz:Int? {preset?.bandMHz}
    var fullChoice: FullTriggerChoice? {
        guard test == .edge, meta.count==16, meta[0]>=0x51600059 else { return nil }
        return FullTriggerChoice(key:half(4,1))
    }

    // The fixed no-DMA self-check has no selection. A short capture
    // carries both its divisor and an explicit bounded key from v249.
    var shortChoice: FullTriggerChoice? {
        guard test == .edge, meta.count==16, meta[0]>=PXIeShortChoiceAPI,
              hi(15)==PXIeStreamDivisor else { return nil }
        return fullChoice
    }

    var published: [String:Int] {
        guard meta.count == 16 else { return [:] }
        switch test {
        case .front:
            var fields = ["AnalogFailure":failure,"AnalogStage":stage,"AnalogReady":(hi(10)>>2)&1,
                    "AnalogFlags":lo(10),"AnalogFrames":lo(4),"AnalogMask0":lo(9),
                    "AnalogMask1":hi(9),"AnalogReturned":hi(10)&1]
            if let value=preset,value.split {
                fields.merge(value.fields){_,x in x}
                return fields
            }
            if meta[0]>=0x5160005f { fields["AnalogRangeMV"]=rangeMV }
            if meta[0]>=0x5160006d { fields["AnalogBandwidthMHz"]=bandMHz }
            return fields
        case .edge:
            var fields=["EdgeFailure":failure,"EdgeStage":stage,"EdgeReady":(hi(13)>>4)&1,
                    "EdgeFlags":lo(9),"EdgeInput":half(4,0),"EdgeRising":hi(4),
                    "EdgePoints":hi(9),"EdgeReturned":hi(13)&1]
            if let selected=shortChoice { fields["EdgeChoice"]=selected.key }
            return fields
        }
    }

    func verified(against profile: TomicProfile) -> Bool {
        matches(profile,fullRate:false)
    }

    // Full-rate and divided reports must never be interchangeable.
    func fullRateEdge(against profile: TomicProfile,previousReceiver:UInt32?=nil) -> Bool {
        test == .edge && matches(profile,fullRate:true,previousReceiver:previousReceiver)
    }

    private func matches(_ base: TomicProfile, fullRate: Bool,previousReceiver:UInt32?=nil) -> Bool {
        guard let profile=base.qualified(preset), meta.count == 16, passed, failure == 0, meta[0] == profile.api, meta[1] != 0,
              "0x"+String(meta[1],radix:16) == registryID, registryID == profile.registryID,
              card == profile.card, tableSHA256 == profile.sha256,
              payload.count == (test == .front ? PXIeAnalogBytes:8*(4*checkpointCount+5)),
              sha256 == CalibrationReport.digest(payload),
              meta[3] == 0, lo(11) == 65535, hi(11) == 65535, hi(7) >= lo(7), hi(7) < 1_450_000,
              test.qualified(published,index:card == "A" ? 0 : 1,choice:fullRate ? fullChoice:shortChoice,
                             checkpoints:checkpointCount) else { return false }
        switch test {
        case .front: return front(profile)
        case .edge: return edge(profile,fullRate:fullRate,previousReceiver:previousReceiver)
        }
    }

    var sums: [[Int]] {
        guard test == .front && payload.count == 7*96*4 else { return [] }
        var values = Array(repeating:Array(repeating:0,count:4),count:7)
        return payload.withUnsafeBytes { (p:UnsafeRawBufferPointer) -> [[Int]] in
            for i in 0..<672 {
                let code = Int(p.loadUnaligned(fromByteOffset:i*4,as:UInt32.self) & 1023 ^ 512) - 512
                guard code > -512 && code < 511 else { return [] }
                values[i/96][i%4] += code
            }
            return values
        }
    }

    struct Response: Encodable {
        let card:String
        let input:Int
        let columns:[Int]
        let initial, positive, negative, returned, measuredStep, predictedStep:Double
    }

    /// Baseline and differential response are independent observations.
    /// Never subtract the baseline from a recording or infer a voltage
    /// calibration from the internally generated step.
    func frontResponse(_ base:TomicProfile) -> [Response]? {
        guard let profile=base.qualified(preset), test == .front, verified(against:profile) else { return nil }
        let rows=sums
        var results=[Response]()
        for input in 0...1 {
            let mask=input==0 ? lo(9):hi(9)
            let columns=(0..<4).filter { mask & (1 << $0) != 0 }
            let high=profile.disconnected(input:input,offsetV:-profile.excursion(input)).plan(profile)
            let low=profile.disconnected(input:input,offsetV:profile.excursion(input)).plan(profile)
            guard rows.count==7, !columns.isEmpty, high.status==PXIeTomicOK, low.status==PXIeTomicOK,
                  high.actualRange==low.actualRange, high.actualRange>0 else { return nil }
            func mean(_ row:Int) -> Double {
                Double(columns.reduce(0) { $0+rows[row][$1] }) / Double(columns.count*24)
            }
            let up=mean(3*input+1), down=mean(3*input+2)
            let estimate=(low.actualOffset-high.actualOffset)*1024/high.actualRange
            guard estimate.isFinite && estimate>0 else { return nil }
            results.append(.init(card:card,input:input,columns:columns,initial:mean(0),positive:up,
                                 negative:down,returned:mean(6),measuredStep:up-down,predictedStep:estimate))
        }
        return results
    }

    // The two spare halfwords carry the compensation codes from v93.
    // Recompute all transitions from the immutable table associated with
    // the capture. Earlier versions always wrote the startup offset again.
    var compensationCodes: [Int]? {
        guard meta.count==16, meta[0]>=0x51600058 else { return nil }
        return test == .front ? [half(12,3),half(13,3)] : [half(5,1),half(5,3)]
    }
    private func serialBudget(_ profile:TomicProfile) -> (writes:Int,commands:Int,delay:Int)? {
        let edge=test == .edge
        let encoded=edge ? [half(5,1),half(5,3)] : [half(12,3),half(13,3)]
        if profile.api<0x51600058 {
            guard encoded==[0,0] else { return nil }
            return edge ? (94,40,304600) : (70,30,302600)
        }
        var commands=edge ? 36:26
        var wait=edge ? 182000:180000
        if profile.api>=0x5160005b {
            commands += edge ? 3:4
            wait += 30500
        }
        for i in 0...1 {
            var choice=profile.disconnected(input:i,rising:!edge || hi(4)==1)
            let mv=profile.range(i)
            let bucket=mv>=20000 ? 2:mv>=2000 ? 1:0
            guard let value=choice.compensation(profile),value.keyMV==[50,2000,20000][bucket],
                  value.offset==692+4*bucket+12*i,
                  encoded[i]==Int(value.code) else { return nil }
            let final:Double=edge ? (hi(4)==1 ? -profile.excursionV:profile.excursionV) : 0
            for offset in [0,final] {
                choice.offsetV=offset
                let setting=choice.plan(profile)
                guard setting.status==PXIeTomicOK else { return nil }
                let shift=setting.offsetDAC != 0x8000
                let adjust=encoded[i] != 0
                commands += (shift ? 1:0)+(adjust ? 1:0)
                let dacUS=(shift ? 30000:0)+(adjust ? 10000:0)
                wait += Int(pxieTomicTransitionUS(UInt32(mv),UInt32(dacUS)))
            }
        }
        if edge && profile.api>=0x5160005c {
            commands += 9
            wait += 90000
            return (2*commands+17,commands,wait)
        }
        return (2*commands+(edge ? 14:10),commands,wait)
    }

    private func front(_ profile: TomicProfile) -> Bool {
        let data = sums
        guard let audit=serialBudget(profile), data.count == 7, hi(4) == 0,
              lo(5)==audit.writes, half(5,2)==audit.commands,
              (28...35).contains(lo(6)), hi(6) == 672, lo(7)==audit.delay,
              lo(8)>=2*audit.commands, hi(8) >= lo(8), hi(8) <= PXIeStreamMaxReads else { return false }
        if profile.api>=0x5160005b {
            guard [0x00100007,0x02100207].contains(hi(10)) else { return false }
        } else if hi(10) != 7 { return false }
        for input in 0...1 {
            var setting = profile.disconnected(input:input)
            for (step,offset) in [0.0,-profile.excursion(input),profile.excursion(input)].enumerated() {
                setting.offsetV = offset
                let p = setting.plan(profile)
                guard p.status == PXIeTomicOK, half(12+input,step) == p.offsetDAC else { return false }
                if step == 0 && (lo(14+input) != p.lowDAC || hi(14+input) != p.highDAC) { return false }
            }
            var mask = 0
            let i = 3*input
            for lane in 0..<4 {
                let start = data[i][lane]
                let up = data[i+1][lane]-start, down = start-data[i+2][lane]
                guard abs(start) <= 120*24, abs(data[i+3][lane]-start) <= 12*24 else { return false }
                if (32*24...288*24).contains(up) && (32*24...288*24).contains(down) && abs(up-down) <= 32*24 {
                    mask |= 1<<lane
                } else if abs(up) > 12*24 || abs(down) > 12*24 { return false }
            }
            if mask != (input == 0 ? lo(9) : hi(9)) { return false }
        }
        return true
    }

    var checkpointCount:Int {
        guard test == .edge, meta.count==16 else { return 0 }
        return meta[0]>=0x5160005c ? PXIeEdgeCheckpoints:7
    }
    var trace: [UInt64] {
        let count=4*checkpointCount+5
        guard checkpointCount>0 && payload.count == count*8 else { return [] }
        return payload.withUnsafeBytes { (p:UnsafeRawBufferPointer) in
            (0..<count).map { p.loadUnaligned(fromByteOffset:$0*8,as:UInt64.self) }
        }
    }

    private func edge(_ profile: TomicProfile, fullRate: Bool,previousReceiver:UInt32?) -> Bool {
        if let rx=previousReceiver, !fullRate || profile.api<0x51600061 || rx != 0x3c076 { return false }
        let ceiling = fullRate ? 16*PXIeCrossStride : PXIeStreamStride-PXIeStreamGuard
        let p:PXIeTomicPlan
        if (fullRate && profile.api>=0x51600059) || (!fullRate && shortChoice != nil) {
            guard let choice=fullChoice, let checked=profile.fullTrigger(choice) else { return false }
            p=checked
        } else {
            guard half(4,1)==0 else { return false }
            p=profile.disconnected(input:lo(4),rising:hi(4) == 1).plan(profile)
        }
        let t = trace
        let points=checkpointCount, end=4*points
        guard let audit=serialBudget(profile), p.status == PXIeTomicOK,
              half(5,0)==p.lowDAC, half(5,2)==p.highDAC,
              lo(6)==audit.writes, half(6,2)==audit.commands, lo(7)==audit.delay, lo(8)<=PXIeStreamMaxReads,
              (audit.writes...PXIeStreamMaxWrites).contains(hi(8)), lo(10) == 1, hi(10) == 0xc03,
              lo(12) == 0x10df, hi(12) == 0x11df, lo(13) == 0x10df, hi(13) == 31,
              lo(14)>=4+2*audit.commands, lo(14) <= lo(8), (points...(127+points)).contains(hi(14)),
              lo(15) == 0, hi(15) == (fullRate ? PXIeCrossDivisor:PXIeStreamDivisor), t.count == end+5,
              ([0,2,0x4000].contains(t[end]&0xffff_ffff) ||
               (previousReceiver==0x3c076 && t[end]==0x3c076)), [0,15].contains(t[end]>>32),
              [t[end]>>32,0x6000f].contains(t[end+1]>>32), t[end+2]>>32 == t[end]>>32,
              t[end+3] == 0, t[end+4] == 2 else { return false }
        let done:[UInt64]=[0,0,0]+Array(repeating:1,count:points-4)+[2]
        for i in 0..<points {
            let n = 4*i
            let state = t[n]&0xffff_ffff, status = t[n]>>32
            guard state == (i == points-1 ? 10 : 5), status & 0x100 == 0, t[n+1] < 300000,
                  t[n+3] == done[i] else { return false }
            if i == points-1 {
                if t[n+2] != 0 || status != 0xc03 { return false }
            } else if t[n+2] < 64 || t[n+2] >= ceiling { return false }
            if i > 0 {
                if t[n+1] < t[n-3] + ((i == 1 || i == 4) ? 2000 : 30000) { return false }
                if done[i] == done[i-1] && t[n+2] <= t[n-2] { return false }
            }
        }
        return true
    }
}


/// Seven FIFO snapshots, each with 24 observations per column. The
/// observed column masks apply only to this FIFO, independent of DMA.
struct FrontDiagnostics: Encodable, Equatable {
    struct Frame: Encodable, Equatable {
        let minimum,maximum,sum,sumSquares:Int
        let mean,acRMS:Double

        init(_ words:[Int]) {
            precondition(words.count==24)
            minimum=words.min()!
            maximum=words.max()!
            sum=words.reduce(0,+)
            sumSquares=words.reduce(0){$0+$1*$1}
            mean=Double(sum)/24
            // The integer difference is exact even for a constant input.
            acRMS=Double(24*sumSquares-sum*sum).squareRoot()/24
        }
    }

    struct Channel: Encodable, Equatable {
        let input,rangeMV,bandMHz:Int
        let columns:[Int]
        let offsetDAC:[Int]
        let lowDAC,highDAC:Int
        let compensation:Int?
        let predictedStep,measuredStep:Double
    }

    struct Column: Encodable, Equatable {
        let column:Int
        let input:Int?
        let frames:[Frame]
        let responseCodes:[Double]
        let maxBaselineACRMS,driftCodes:Double
        let errorCodes,otherPeakCodes:Double?
    }

    let version:Int
    let card,registryID,tableSHA256,payloadSHA256:String
    let samplesPerFramePerColumn=24
    let physicalChannelsVerified=false,voltageVerified=false
    let channels:[Channel]
    let columns:[Column]

    init?(_ report:AnalogReport,profile:TomicProfile) {
        guard report.test == .front, report.meta.count==16,report.meta[0]==profile.api,
              let rows=report.frontResponse(profile),rows.count==2,let preset=report.preset
        else {return nil}
        version=profile.version
        card=report.card
        registryID=report.registryID
        tableSHA256=report.tableSHA256
        payloadSHA256=report.sha256
        let paths=rows.map { row -> Channel in
            let i=row.input,v=report.meta[12+i],t=report.meta[14+i]
            let offsets=(0...2).map{Int((v>>(16*$0))&65535)}
            return Channel(input:i,rangeMV:preset.range(i),bandMHz:preset.band(i),
                           columns:row.columns,offsetDAC:offsets,lowDAC:Int(t&0xffff_ffff),
                           highDAC:Int(t>>32),compensation:report.compensationCodes?[i],
                           predictedStep:row.predictedStep,measuredStep:row.measuredStep)
        }
        channels=paths
        columns=report.payload.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) -> [Column] in
            var result=[Column]()
            for col in 0..<4 {
                var frames=[Frame]()
                for row in 0..<7 {
                    var values=[Int]()
                    for sample in 0..<24 {
                        let offset=(row*96+sample*4+col)*4
                        let raw=bytes.loadUnaligned(fromByteOffset:offset,as:UInt32.self)
                        values.append((Int(UInt32(littleEndian:raw)&1023)^512)-512)
                    }
                    frames.append(Frame(values))
                }
                let step=[frames[1].mean-frames[2].mean,frames[4].mean-frames[5].mean]
                let peak=max(frames[0].acRMS,frames[3].acRMS,frames[6].acRMS)
                let path=paths.first{$0.columns.contains(col)}
                let residual=path.map{step[$0.input]-$0.predictedStep}
                // Every change is measured from the preceding centre,
                // including the centre shared by the two excursions.
                let other=path.map { p -> Double in
                    let j=(1-p.input)*3
                    return max(abs(frames[j+1].mean-frames[j].mean),
                               abs(frames[j+2].mean-frames[j].mean))
                }
                result.append(Column(column:col,input:path?.input,frames:frames,responseCodes:step,
                                     maxBaselineACRMS:peak,driftCodes:frames[6].mean-frames[0].mean,
                                     errorCodes:residual,otherPeakCodes:other))
            }
            return result
        }
    }

    static func archived(table:Data,front:Data) throws -> Self {
        guard table.count<=1024*1024,front.count<=1024*1024 else {throw invalid}
        let t=try JSONDecoder().decode(CalibrationReport.self,from:table)
        let r=try JSONDecoder().decode(AnalogReport.self,from:front)
        guard let p=TomicProfile(t,card:r.card,registryID:r.registryID,use:.edgeArchive),
              let d=Self(r,profile:p) else {throw invalid}
        return d
    }
    private static var invalid:ScopeError {ScopeError("The seven-frame analog front-end report and calibration table must come from the same board and version")}
}
