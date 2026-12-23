import Foundation

/// Four independent recordings of the same analog path. Compare raw
/// codes against each input's own programmed DAC change before assigning
/// any columns. This result does not modify the set of scaled layouts.
struct StreamResponse: Encodable, Equatable, Sendable {
    struct Lane:Encodable,Equatable,Sendable {
        let column:Int
        let deltaCodes:[Double]
        let baselineDriftCodes:Double
        let railHits:Int
        let internalInput:Int?
        enum Keys:String,CodingKey {case column,deltaCodes,baselineDriftCodes,railHits,internalInput}
        func encode(to encoder:Encoder) throws {
            var c=encoder.container(keyedBy:Keys.self)
            try c.encode(column,forKey:.column)
            try c.encode(deltaCodes,forKey:.deltaCodes)
            try c.encode(baselineDriftCodes,forKey:.baselineDriftCodes)
            try c.encode(railHits,forKey:.railHits)
            try c.encode(internalInput,forKey:.internalInput)
        }
    }

    let card,tableSHA256:String
    let divider,rangeMV,bandMHz,groups:Int
    let rangesMV,bandsMHz,impedanceOhms,bandwidthMHz:[Int]?
    let offsets:[[Int]]
    let runs:[RingCodeLevels]
    let predictedDeltaCodes:[Double]
    let lanes:[Lane]
    let consistent:Bool
    let physicalChannelsVerified=false,voltageVerified=false,sampleOrderVerified=false

    static var invalid:ScopeError {ScopeError("Four consecutive offset recordings and their adjacent front-end files must share the board, binding and front-end configuration")}

    static func identify(column:Int,observed:[Double],rails:Int,expected:[Double]) throws -> Lane {
        guard (0...3).contains(column),observed.count==4,rails>=0,expected.count==2,
              observed.allSatisfy({(-512...511).contains($0)}),
              expected.allSatisfy({(32...190).contains(abs($0))}) else {throw invalid}
        let base=(observed[0]+observed[3])/2
        let drift=observed[3]-observed[0]
        let delta=[observed[1]-base,observed[2]-base]
        let matching=(0...1).filter { i in
            rails==0 && abs(drift)<=3 && abs(delta[1-i])<=3 &&
                abs(delta[i]-expected[i])<=max(4,0.12*abs(expected[i]))
        }
        return Lane(column:column,deltaCodes:delta,baselineDriftCodes:drift,railHits:rails,
                    internalInput:matching.count==1 ? matching[0]:nil)
    }

    static func rounds(_ r:RingReport)->ClosedRange<Int> {
        if r.normalInputClock,r.checkedInputClock,
           let block=responseGroup(r.round) {return block}
        switch r.seconds {
        case 9: return 5...8
        case 15: return 9...12
        default: return 1...4
        }
    }

    // Only a checked ordinary two-input clock may start another block.
    // Fixed clock sweeps use the duration to identify their block.
    static func responseGroup(_ ordinal:Int)->ClosedRange<Int>? {
        guard (1...PXIeRingRounds).contains(ordinal) else {return nil}
        let base=ordinal-((ordinal-1)%4)
        return base...(base+3)
    }

    static func folderNames(_ ordinal:Int)->[String] {
        guard responseGroup(ordinal) != nil else {return []}
        return ordinal<10 ? ["round-\(ordinal)","round-0\(ordinal)"] : ["round-\(ordinal)"]
    }

    // The archived ZIPs use two digits. A group can include 09 and 10.
    // Do not guess between two sets of sibling folders.
    static func sibling(_ file:URL,ordinal:Int,other:Int,
                        exists:(URL)->Bool={FileManager.default.fileExists(atPath:$0.path)})->URL? {
        guard file.isFileURL,ordinal != other,let block=responseGroup(ordinal),block.contains(other),
              folderNames(ordinal).contains(file.deletingLastPathComponent().lastPathComponent) else {return nil}
        let root=file.deletingLastPathComponent().deletingLastPathComponent()
        let candidates=folderNames(other).map{
            root.appendingPathComponent($0,isDirectory:true).appendingPathComponent(file.lastPathComponent)
        }.filter(exists)
        return candidates.count==1 ? candidates.first:nil
    }

    static func eligible(_ r:RingReport,ord:Int)->Bool {
        guard r.stimulus==nil,(!r.normalInputClock || r.checkedInputClock),rounds(r).contains(ord),r.origin=="directDMA",r.round==ord,
              r.probeVersion>=125,r.validPrior,r.pairedArm==nil,r.finiteSource==PXIeRingAfterFront,
              !r.stoppedEarly,!r.circular,let f=r.front,f.acMask==0,
              f.loadMask==0 || r.probeVersion>=174,let steps=f.steps(version:r.probeVersion),
              steps.count==2 else {return false}
        let point=ord-rounds(r).lowerBound
        if point==0 || point==3 {return steps==[0,0]}
        return steps[2-point]==0 && (2...4).contains(abs(steps[point-1]))
    }

    /// Require four original, closed files. The displayed report can be
    /// supplied as an anchor to prevent silently replacing the open run.
    init(_ urls:[URL],anchor:RingReport?=nil) throws {
        guard urls.count==4,Set(urls.map(\.standardizedFileURL)).count==4 else {throw Self.invalid}
        var samples=[RingCodeLevels](),rawOffsets=[[Int]](),predictions=[Double]()
        var paths=Set<String>(),prior=0
        var baseline:RingReport?
        var original:Data?
        var firstPlan:[PXIeTomicPlan]=[]
        for (i,url) in urls.enumerated() {
            try Task.checkCancellation()
            guard url.isFileURL,url.pathExtension.lowercased()=="pxstream",
                  paths.insert(url.resolvingSymlinksInPath().path).inserted,
                  try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey]).isRegularFile==true,
                  try url.resourceValues(forKeys:[.isSymbolicLinkKey]).isSymbolicLink==false
            else {throw Self.invalid}
            let file=try RingFile.open(url)
            let r=file.report
            let round=Self.rounds(baseline ?? r).lowerBound+i
            if baseline==nil {
                baseline=r
                // Later groups inherit a nonzero cursor. The individual
                // file validates the cursor. The enclosing session checks
                // continuity to the previous rate when both are present.
                if round>1 {prior=r.previousStop}
            }
            if let anchor,anchor.round==round,anchor != r {throw Self.invalid}
            guard Self.eligible(r,ord:round),let first=baseline,let f=first.front,let active=r.front,
                  r.card==first.card,r.registryID==first.registryID,r.probeVersion==first.probeVersion,
                  r.seconds==first.seconds,r.groups==first.groups,r.divisor==first.divisor,r.previousStop==prior,
                  active.binding==f.binding,active.tableSHA256==f.tableSHA256,
                  active.presetKey==f.presetKey,active.loadMask==f.loadMask,
                  let x=active.fields["RingFrontOffset0"],let y=active.fields["RingFrontOffset1"],
                  file.levels.lanes.count==4 else {throw Self.invalid}
            let bytes=try StreamLevels.data(file)
            if original==nil { original=bytes }
            guard bytes==original else {throw Self.invalid}
            let plan=try JSONDecoder().decode(StreamFrontPlan.self,from:bytes)
            let enc=JSONEncoder()
            enc.outputFormatting=[.sortedKeys]
            guard try enc.encode(plan)==bytes else {throw Self.invalid}
            let (profile,position)=try plan.archived(r)
            let settings=(0...1).map {position.plan(profile,input:$0)}
            guard settings.map({Int($0.offsetDAC)})==[x,y] else {throw Self.invalid}
            if i==0 {firstPlan=settings}
            if i==1 || i==2 {
                let j=i-1
                let a=firstPlan[j],b=settings[j]
                guard a.adc==2*j,b.adc==2*j,a.actualRange==b.actualRange,a.actualRange>0,
                      settings[1-j].offsetDAC==firstPlan[1-j].offsetDAC else {throw Self.invalid}
                // The common residual offset cancels. Use the two actual
                // DAC values after rounding, with the sign of ADC codes.
                let expected=1024*(a.actualOffset-b.actualOffset)/a.actualRange
                guard (32...190).contains(abs(expected)) else {throw Self.invalid}
                predictions.append(expected)
            }
            if i==3,rawOffsets.first != [x,y] {throw Self.invalid}
            rawOffsets.append([x,y])
            samples.append(file.levels)
            prior=Int(r.summary[2]&0xffffffff)
        }
        try Task.checkCancellation()
        guard let first=baseline,let f=first.front,anchor.map({Self.rounds(first).contains($0.round)}) ?? true
        else {throw Self.invalid}
        card=first.card
        divider=first.divisor
        tableSHA256=f.tableSHA256
        groups=first.groups
        rangeMV=f.rangeMV
        bandMHz=f.bandMHz
        rangesMV=f.split ? f.rangesMV:nil
        bandsMHz=f.split ? f.bandsMHz:nil
        impedanceOhms=f.loadMask==0 ? nil:f.impedanceOhms
        bandwidthMHz=f.loadMask==0 ? nil:f.bandwidthMHz
        runs=samples
        offsets=rawOffsets
        predictedDeltaCodes=predictions
        let matches=try (0...3).map { k -> Lane in
            let row=samples.map {$0.lanes[k]}
            guard row.allSatisfy({$0.column==k}) else {throw Self.invalid}
            let rails=row.reduce(0) {$0+$1.atMinRail+$1.atMaxRail}
            return try Self.identify(column:k,observed:row.map(\.mean),rails:rails,expected:predictions)
        }
        lanes=matches
        consistent=(0...1).allSatisfy { input in matches.filter {$0.internalInput==input}.count==2 }
    }

    func csv()->String {
        var rows=["card,divisor,lane,internal_input,delta_0,delta_1,predicted_0,predicted_1,baseline_drift,rail_hits,two_per_input,table_sha256,physical_channels_verified,voltage_verified,sample_order_verified"]
        for row in lanes {
            var fields=[card,String(divider),String(row.column),row.internalInput.map(String.init) ?? ""]
            fields += (row.deltaCodes+predictedDeltaCodes).map {String($0)}
            fields += [String(row.baselineDriftCodes),String(row.railHits),String(consistent),tableSHA256,
                       "false","false","false"]
            rows.append(fields.joined(separator:","))
        }
        return (rows+[""]).joined(separator:"\n")
    }
}
