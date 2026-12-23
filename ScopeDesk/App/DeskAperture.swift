import Foundation
import CryptoKit
import Accelerate

/// Load the immutable probe declaration next to a full-rate recording.
/// File timestamps, a common PCI domain and a shared trigger are all
/// insufficient evidence of a same-node calibration.
struct DeskProbeChain {
    struct Note:Codable,Equatable {
        let command:String
        let version,round:Int
        let registryIDs,bindings:[String]
        let file,declaredWiring:String
        let previousSession:String?
        let externalInputs:[String]
        let inputOhms,rangeMVpp,bandwidthMHz:Int
        let coupling,internalStep,backplane:String
        let pfiOutputRequested,wiringVerified,relativeDelayVerified:Bool
        let referenceTicks:[[UInt64]]
        let dataSHA256:[[String]]
        let oscillator:DeskClockEvidence?
    }
    let note:Note
    let order:[JointSeriesPass]
    let tableDigests:[String]
    let file:PairedAnalogFile
    static let declarations=["open","same-a0-b1-10x","split-a0-b1-10x","swap-a0-b1-10x"]
    static let sidecar="paired-probes.json"
    static var invalid:ScopeError {ScopeError(L("The probe wiring, file or capture history does not match this calibration."))}

    init(_ file:PairedAnalogFile) throws {
        let parent=file.url.deletingLastPathComponent()
        let tag=parent.appendingPathComponent(Self.sidecar)
        guard file.url.standardizedFileURL==file.url.resolvingSymlinksInPath(),
              file.url.lastPathComponent=="AB.pxjoint",
              UUID(uuidString:parent.lastPathComponent)?.uuidString==parent.lastPathComponent,
              tag.resolvingSymlinksInPath()==tag,
              let handle=try? FileHandle(forReadingFrom:tag) else {throw Self.invalid}
        defer {try? handle.close()}
        guard let bytes=try handle.read(upToCount:16385),bytes.count<=16384,
              let n=try? JSONDecoder().decode(Note.self,from:bytes) else {throw Self.invalid}
        let h=file.header.source, c=file.checks
        let digest=[h.a.table.sha256,h.b.table.sha256].compactMap{$0}
        let orders=try JointSeriesPass.metadata(h,c)
        let clock=n.oscillator != nil
        let labels=clock ? DeskClockEvidence.wiring:Self.declarations
        guard h.source=="directDMA",!h.provenance.simulated,h.sharedBurst,
              h.stepLayout?.depth == .four,c.spacings.count==6,
              c.burstTrigger==FullTriggerChoice(input:1,rising:true,levelMV:0),
              orders.count==2,orders.allSatisfy({$0.number==n.round}),
              let ids=h.bindings,ids.count==2,Set(ids).count==2,
              n.command==(clock ? DeskClockEvidence.command:"desk-p6139b-pair"),
              n.version>=(clock ? OscillatorReceipt.firstVersion:292),digest.count==2,
              let front=TomicFrontPreset(rangeMV:1000,bandMHz:n.bandwidthMHz,version:n.version),
              front.field==1000 || (clock && n.version>=Int(PXIeWidePilotAPI)-0x51600000+5 &&
                                    front.field==PXIeWidePilotFront),
              [h.a,h.b].allSatisfy({$0.table.version==n.version && $0.front.rangeMV==1000 &&
                  $0.front.bandMHz==n.bandwidthMHz && $0.front.preset==front}),
              n.registryIDs==[h.a.table.registryID,h.b.table.registryID],n.bindings==ids,
              n.file==file.url.path,(1...labels.count).contains(n.round),
              (clock ? DeskClockEvidence.accepts(n.declaredWiring,stage:n.round,version:n.version)
                     : n.declaredWiring==labels[n.round-1]),
              n.externalInputs==(n.round==1 ? []:["A0:10x","B1:10x"]),
              n.inputOhms==1_000_000,n.rangeMVpp==1000,n.coupling=="DC",
              n.internalStep=="A1 rising 0 mV",n.backplane=="PXI_Trig0",
              n.pfiOutputRequested==h.pulseClock,
              h.pulseClock==(clock && DeskClockEvidence.isPulse(n.declaredWiring)),
              !h.pulseClock || front.field==PXIeWidePilotFront,
              !n.wiringVerified,!n.relativeDelayVerified,
              n.dataSHA256==file.header.summaries.map(\.dataSHA256),
              n.referenceTicks==[c.recordsA,c.recordsB].map({$0.map(\.reference)}),
              (n.round==1)==(n.previousSession==nil)
        else {throw Self.invalid}
        if let previous=n.previousSession {
            guard UUID(uuidString:previous)?.uuidString==previous,
                  previous != parent.lastPathComponent else {throw Self.invalid}
        }
        try n.oscillator?.check(file,round:n.round,order:orders)
        self.file=file;note=n;order=orders;tableDigests=digest
    }

    func previous() throws -> Self {
        guard let session=note.previousSession,note.round>1 else {throw Self.invalid}
        let url=file.url.deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(session).appendingPathComponent("AB.pxjoint")
        guard url.resolvingSymlinksInPath()==url else {throw Self.invalid}
        let old=try Self(PairedAnalogFile.open(url))
        if let clock=note.oscillator {
            guard let prior=old.note.oscillator,clock.follows(prior,round:note.round),
                  DeskClockEvidence.follows(note.declaredWiring,prior:old.note.declaredWiring) else {throw Self.invalid}
        }
        guard old.note.command==note.command,old.note.round==note.round-1,old.note.version==note.version,
              old.tableDigests==tableDigests,old.note.bindings==note.bindings,old.note.bandwidthMHz==note.bandwidthMHz,
              old.note.registryIDs==note.registryIDs,old.order.map(\.last)==order.map(\.previous)
        else {throw Self.invalid}
        return old
    }

    func references() throws -> (quiet:Self,same:Self) {
        guard note.round>=2 else {throw Self.invalid}
        var same=self
        let reference=note.oscillator==nil ? 2:min(note.round,4)
        while same.note.round>reference {try Task.checkCancellation();same=try same.previous()}
        var quiet=try same.previous()
        while quiet.note.round>1 {try Task.checkCancellation();quiet=try quiet.previous()}
        return (quiet,same)
    }

    func origin(_ slot:Int) throws -> InterleaveDSP.Origin {try Self.origin(file,slot)}
    static func origin(_ file:PairedAnalogFile,_ slot:Int) throws -> InterleaveDSP.Origin {
        let c=file.checks
        guard c.recordsA.indices.contains(slot),c.recordsB.indices.contains(slot) else {throw Self.invalid}
        let a=c.recordsA[slot],b=c.recordsB[slot]
        func group(_ r:FullAnalogRecord)->Int {r.first+r.origin.before-8*Int(r.reference-r.start)}
        let fine=group(a)
        guard group(b)==0,let t=a.timing,t.divisor==1,
              t.referenceGroup==a.first+a.origin.before,
              fine==Int(floor((Double(t.phase)-Double(t.clampedCode-t.minCode)/Double(t.maxCode-t.minCode))/2))
        else {throw Self.invalid}
        return .init(senderGroup:fine,receiverGroup:0,tickDelta:Int64(b.reference)-Int64(a.reference))
    }
}

extension ScopeFrame.FIRDisplay {
    var title:String {
        switch self {
        case .codes:return L("ADC codes")
        case .input:return L("BNC · mV estimate")
        case .relative:return L("BNC · ΔmV from open")
        case .tip10:return L("10× tips · ΔmV from open")
        }
    }
}

/// Derived full-rate samples stay separate from all original codes and
/// measurement receipts. No calibration is inferred from a Stream layout.
struct DeskCorrected {
    let source:SD200Recording
    let report:DeskAperture.Report
    var slot,page:Int
    var pilotURL:URL?=nil
    var display:ScopeFrame.FIRDisplay = .codes
}

enum DeskAperture {
    typealias DSP=InterleaveDSP
    typealias Display=ScopeFrame.FIRDisplay
    struct Level:Codable,Sendable {
        let input,tableSHA256:String
        let offsetDAC:Int
        let mvPerCode,tableZeroMV:Double
        let openSegmentsCode:[Double]?
        let openMeanCode:Double?
        let declaredProbeFactor:Int?
        let voltageVerified:Bool

        init(input:String,table:String,scale:CenteredLevels.Scale,open:[Double]?=nil) {
            self.input=input;tableSHA256=table;offsetDAC=scale.offsetDAC
            voltageVerified=false
            mvPerCode=scale.mvPerCode;tableZeroMV=scale.zeroMV
            openSegmentsCode=open
            openMeanCode=open.map{$0.reduce(0,+)/Double($0.count)}
            declaredProbeFactor=open==nil ? nil:10
        }
        static func choices(_ levels:[Self]?,inputs:[String],control:String?,simulated:Bool)->[Display] {
            guard let levels,levels.map(\.input)==inputs else {return [.codes]}
            if inputs==["A0","B1"],!simulated,control != nil,levels.allSatisfy({$0.openMeanCode != nil}) {
                return [.codes,.relative,.tip10]
            }
            return inputs.count==1 && levels[0].openMeanCode==nil ? [.codes,.input]:[.codes]
        }

        static func describe(_ info:inout [String:String],display:Display,third:DSP.ThirdHarmonic?,levels:[Self]?,control:String?) throws {
            display.describe(&info,band:third?.fifth != nil ? .fifth:third==nil ? .fundamental:.third)
            if display.fromOpen {info["openSHA256"]=control}
            if display != .codes,let levels {
                for row in levels {
                    let scale=try row.coefficients(display)
                    info[row.input+"MVPerCode"]=String(scale.gain)
                    info[row.input+"InterceptMV"]=String(scale.offset)
                }
            }
        }

        func coefficients(_ display:Display) throws -> (gain:Double,offset:Double) {
            guard mvPerCode>0,mvPerCode.isFinite,tableZeroMV.isFinite else {throw invalid}
            switch display {
            case .codes:return (1,0)
            case .input:
                guard openMeanCode==nil else {throw invalid}
                return (mvPerCode,tableZeroMV)
            case .relative,.tip10:
                guard let baseline=openMeanCode,baseline.isFinite,declaredProbeFactor==10 else {throw invalid}
                let scale=mvPerCode*Double(display.factor)
                return (scale,-baseline*scale)
            }
        }

        /// DC response of the two filters, including their half offset.
        /// Optional harmonic matching preserves each DC gain.
        static func baseline(_ rows:[[Double]],channel:Int,pair:DSP.Pair,center:Double)->[Double]? {
            guard rows.count==4,rows.allSatisfy({$0.count==4}),pair.valid,(0...1).contains(channel) else {return nil}
            let factor=sqrt(pair.oddOverEven)
            let values=rows.map { row -> Double in
                let a=(row[channel*2]-center+pair.oddMinusEvenCode/2)*factor
                let b=(row[channel*2+1]-center-pair.oddMinusEvenCode/2)/factor
                return center+(a+b)/2
            }
            guard values.allSatisfy({$0.isFinite && abs($0)<511}),
                  values.max()!-values.min()! <= 2 else {return nil}
            return values
        }
    }
    struct SpectralCheck:Encodable,Sendable {
        let before,after:DSP.Spectrum
    }

    struct HarmonicResult:Encodable,Sendable {
        var spectrum:SpectralCheck?
        let hz:Double
        let peakCodes:[Double]
        let imageBeforeDBc,imageAfterDBc:[Double]

        init(_ high:DSP.Reading,_ final:DSP.Reading,reference:Bool,fifth:Bool=false) throws {
            guard high.pairs.count==final.pairs.count,abs(final.hz/high.hz-1)<0.0001,
                  final.minCoherence>0.998,final.peaksCode.allSatisfy({$0 >= (fifth ? 0.95:3.8)})
            else {throw DSP.Failure.unstable}
            hz=high.hz
            peakCodes=high.peaksCode
            imageBeforeDBc=high.pairs.map{$0.imageDBc(high.hz)}
            imageAfterDBc=final.pairs.map{$0.imageDBc(final.hz)}
            // Require a clean residual and reject degradation of an
            // already clean reference above the -64 dBc comparison floor.
            if reference && !zip(imageBeforeDBc,imageAfterDBc).allSatisfy({a,b in
                fifth ? Self.fifthPass(a,b):b <= -48 && b<=max(-64,a+1)
            }) {throw fifth ? fifthRejected:validation}
        }
        static func fifthPass(_ before:Double,_ after:Double)->Bool {
            after <= -40 && after<=max(-52,before-10)
        }
    }
    struct Segment:Encodable,Sendable {
        let segment:Int
        let timing:DSP.Origin?
        let appliedDelayPS:Double
        let firstGroup,groups:Int
        let before,after:DSP.Reading?
        let railCounts:[Int]
        let imageBeforeDBc,imageAfterDBc:[Double]
        let phaseBeforeDeg,phaseAfterDeg:Double?
        let third,fifth:HarmonicResult?
        let fifthShares:[Double]?
        let spectrum:SpectralCheck?
        var pulseBefore:PulsePilot.Reading?
        var pulseAfter:PulsePilot.Reading?
        var edgePage:Int? {
            guard let edges=pulseAfter?.edges else {return nil}
            // Favor a rising transition well away from either page boundary.
            let width=FullAnalogFile.pageSize
            func gap(_ e:PulsePilot.Edge) -> Int {abs((firstGroup+e.group)%width-width/2)}
            guard let e=edges.filter(\.rising).min(by:{gap($0)<gap($1)}) else {return nil}
            return 1+(firstGroup+e.group)/width
        }
    }
    struct Report:Encodable,Sendable {
        let format:String
        let fileSHA256,referenceSHA256:String
        let controlSHA256:String?
        let inputs:[String]
        let nominalHz:Double
        let sampleIntervalPS=400
        let taps=2*DSP.radius+1
        var spectralMethod="Blackman-65536-7"
        var pulse:Bool {spectralMethod==PulsePilot.method}
        let phaseTraceMethod:String?
        let acquisitionMode="fullRate"
        let absoluteDelayVerified=false
        let timebaseVerified=false
        let hardwareClockAdjusted:Bool
        let clockEvidence:DeskClockEvidence?
        let referenceHz:Double
        let nominalClock=true
        let trainingSegments:[Int]
        let referenceHoldout:[Segment]
        let reviewWiring:String?
        let reversal:DSP.Reversal?
        let repeatedReference:DSP.Reversal.Direction?
        let alignment:DSP.Alignment?
        let corrections:[DSP.Pair]
        let thirdHarmonic:DSP.ThirdHarmonic?
        let centers:[Double]
        let levels:[Level]?
        var displays:[Display] {
            Level.choices(levels,inputs:inputs,control:controlSHA256,simulated:simulated)
        }
        let segments:[Segment]
        let simulated:Bool
    }

    static func accepts(_ r:SD200Recording)->Bool {
        if case .joint(let file,_)=r {
            return file.header.source.sharedBurst && file.header.source.slots==4 &&
                FileManager.default.fileExists(atPath:file.url.deletingLastPathComponent()
                    .appendingPathComponent(DeskProbeChain.sidecar).path)
        }
        return r.supportsPairs && r.fixedLevels != nil &&
            (r.sections.count>=2 || (r.sections.count==1 && r.provenance?.simulated==false &&
                                      r.provenance?.encodedOrigin=="directDMA"))
    }

    static var invalid:ScopeError {ScopeError(L("A valid full-rate calibration recording is required."))}
    static var multiRequired:ScopeError {ScopeError(L("A single segment needs a separate pilot with at least two segments from the same input and binding."))}
    static var pulseRejected:ScopeError {ScopeError(L("The PFI 1 transitions are weak, clipped or inconsistent. Check both probes and the reference connection."))}
    static var rejected:ScopeError {ScopeError(L("The reference tone is weak, clipped or unstable. No correction was applied."))}
    static var thirdRejected:ScopeError {ScopeError(L("The third harmonic is weak, unstable or inconsistent with the fundamental. Use a different pilot or turn off third-harmonic correction."))}
    static var fifthRejected:ScopeError {ScopeError(L("The fifth harmonic failed its signal, filter or independent image check. Try the third harmonic alone."))}
    static var validation:ScopeError {ScopeError(L("Independent segments failed the gain or timing check. No correction was applied."))}

    private struct Source {
        let recording:SD200Recording
        let note:DeskProbeChain?
        let laneIndices:[Int]
        let digest:String
        let inputs:[String]

        // Only for a just-closed, independently checked capture whose
        // sidecar cannot exist until the pilot is measured.
        init(pilot file:PairedAnalogFile) throws {
            guard file.header.source.slots==4,file.header.source.sharedBurst,
                  !file.header.source.provenance.simulated,
                  file.checks.burstTrigger==FullTriggerChoice(input:1,rising:true,levelMV:0)
            else {throw invalid}
            recording = .joint(file,0);note=nil;digest=file.fileSHA256
            laneIndices=[0,1,6,7];inputs=["A0","B1"]
        }

        init(_ r:SD200Recording,input:Int) throws {
            guard (0...1).contains(input),accepts(r) else {throw invalid}
            recording=r
            if case .joint(let file,_)=r {
                guard input==0 else {throw invalid}
                digest=file.fileSHA256
                note=try DeskProbeChain(file)
                laneIndices=[0,1,6,7]
                inputs=["A0","B1"]
            } else {
                guard let scales=r.fixedLevels,scales.scales.indices.contains(input),
                      scales.scales[input].columns==[2*input,2*input+1] else {throw invalid}
                let data:Data
                switch r {
                case .manual(let f,_):data=f.sourceDigest
                case .passive(let f,_):data=f.sourceDigest
                case .input(let f,_):data=f.sourceDigest
                default:throw invalid
                }
                digest=data.map{String(format:"%02x",$0)}.joined()
                note=nil
                laneIndices=[2*input,2*input+1]
                inputs=[scales.card+String(input)]
            }
        }

        /// A0 is biased UP before the A1 step sequence. B1 is held at
        /// its own centered setting. Never borrow A1's changing intercept
        /// or infer equal voltage scales from equal nominal ranges.
        func levels(_ open:[[Double]],pairs:[DSP.Pair],centers:[Double])->[Level]? {
            if let chain=note {
                let file=chain.file
                let a=file.header.source.a
                guard inputs==["A0","B1"],pairs.count==2,centers.count==2,
                      let profile=TomicProfile(a.table,card:"A",registryID:a.table.registryID,
                          use:.fastArchive(fixture:false))?.qualified(a.front.preset),
                      !profile.split,a.words.count>46,
                      let b=file.listenerLevels,b.card=="B",b.scales.count==2,
                      b.scales[1].columns==[2,3],b.tableSHA256==chain.tableDigests[1],
                      let left=Level.baseline(open,channel:0,pair:pairs[0],center:centers[0]),
                      let right=Level.baseline(open,channel:1,pair:pairs[1],center:centers[1])
                else {return nil}
                let up=profile.disconnected(input:0,offsetV: -profile.excursionV,rising:true).plan(profile)
                guard let applied=TomicPreviewScale(up),up.adc==0,
                      UInt64(up.offsetDAC)==(a.words[32+14]>>16)&0xffff else {return nil}
                let first=CenteredLevels.Scale(input:0,columns:[0,1],offsetDAC:Int(up.offsetDAC),
                              mvPerCode:applied.voltsPerCode*1000,zeroMV:applied.zeroCodeVolts*1000)
                return [Level(input:"A0",table:chain.tableDigests[0],scale:first,open:left),
                        Level(input:"B1",table:chain.tableDigests[1],scale:b.scales[1],open:right)]
            }
            guard let table=recording.fixedLevels,inputs.count==1,
                  let i=inputs[0].last?.wholeNumberValue,table.scales.indices.contains(i),
                  table.scales[i].columns==[2*i,2*i+1] else {return nil}
            return [Level(input:inputs[0],table:table.tableSHA256,scale:table.scales[i])]
        }

        func compatible(with reference:Source) -> Bool {
            // Check the decoded format. Changing the filename cannot make
            // a manual capture interchangeable with a comparator record.
            switch (recording,reference.recording) {
            case (.manual,.manual),(.input,.input):break
            default:return false
            }
            guard inputs==reference.inputs,note==nil,reference.note==nil,
                  let a=recording.fixedLevels,let b=reference.recording.fixedLevels,
                  let driver=recording.provenance,let bindings=driver.bindings,
                  !driver.simulated,driver.encodedOrigin=="directDMA",bindings.count==2,Set(bindings).count==2,
                  reference.recording.provenance==driver,
                  a.tableSHA256==b.tableSHA256,a.version==b.version,a.registryID==b.registryID,
                  a.card==b.card,a.coupling==b.coupling,a.impedanceOhms==b.impedanceOhms,
                  a.rangeMV==b.rangeMV,a.rangesMV==b.rangesMV,a.bandMHz==b.bandMHz,a.bandsMHz==b.bandsMHz,
                  a.bandwidthMHz==b.bandwidthMHz,a.requestedOffsetMV==b.requestedOffsetMV,
                  a.scales==b.scales,a.groupsPerSlot==b.groupsPerSlot else {return false}
            return true
        }

        var count:Int {recording.sections.count}

        func scan(_ slots:[Int],groups:Range<Int>=0..<FullAnalogRecord.groups,
                  _ body:(Int,[[Double]]) throws -> Void) throws {
            let pageSize=FullAnalogFile.pageSize,n=FullAnalogRecord.groups
            guard !groups.isEmpty,groups.lowerBound>=0,groups.upperBound<=n,
                  recording.pages==FullAnalogFile.pages else {throw invalid}
            let pages=(groups.lowerBound/pageSize+1)...((groups.upperBound-1)/pageSize+1)
            func read(_ loader:(Int,Int)throws->(Int,[[Int16]])) throws {
                for slot in slots {
                    guard slot>=0,slot<count else {throw invalid}
                    try autoreleasepool {
                        var columns=Array(repeating:[Int16](),count:laneIndices.count)
                        for k in columns.indices {columns[k].reserveCapacity(groups.count)}
                        for page in pages {
                            try Task.checkCancellation()
                            let (start,c)=try loader(page,slot)
                            guard start==(page-1)*pageSize,c.count==(laneIndices.count==2 ? 4:8),
                                  c.allSatisfy({$0.count==min(n-start,pageSize)}) else {throw invalid}
                            let shared=groups.clamped(to:start..<(start+c[0].count))
                            guard !shared.isEmpty,shared.lowerBound==groups.lowerBound+columns[0].count
                            else {throw invalid}
                            let band=(shared.lowerBound-start)..<(shared.upperBound-start)
                            for (j,lane) in laneIndices.enumerated() {columns[j].append(contentsOf:c[lane][band])}
                        }
                        guard columns[0].count==groups.count else {throw invalid}
                        try body(slot,columns.map(DSP.codes))
                    }
                }
            }
            switch recording {
            case .joint(let file,_):
                try file.withVerifiedPages {fetch in
                    try read { page,slot in
                        let block=try fetch(page,slot)
                        return (block.first,block.columns)
                    }
                }
            case .manual(let f,_):try f.withVerifiedPages {try read($0)}
            case .input(let f,_):try f.withVerifiedPages {try read($0)}
            case .passive(let f,_):try f.withVerifiedPages {try read($0)}
            default:throw invalid
            }
        }
    }

    static func clockPilot(_ file:PairedAnalogFile,open:Bool) throws -> ClockDeskew.Measurement? {
        let source=try Source(pilot:file)
        if file.header.source.pulseClock {
            var data=[PulsePilot.Reference]()
            do {
                try source.scan(Array(0..<4)) { slot,x in
                    if open {try PulsePilot.open(x)}
                    else {data.append((try DeskProbeChain.origin(file,slot),try PulsePilot.measure(x)))}
                }
                return try open ? nil:PulsePilot.observation(data)
            } catch is DSP.Failure {throw pulseRejected}
        }
        var data=[(DSP.Origin,DSP.Reading)]()
        do {
            try source.scan(Array(0..<4)) { slot,x in
                if open {
                    try requireQuiet(x,near:ClockDeskew.nominalHz)
                } else {
                    let reading=try DSP.measure(x,near:ClockDeskew.nominalHz)
                    let check=try DSP.Spectrum.measure(x,frequencies:[reading.hz])[0]
                    guard let angle=check.phaseDeg,let phase=reading.relativePhaseRad,
                          (check.coherence ?? 0)>0.98,
                          abs(DSP.wrap(angle * .pi/180-phase))*1e12/(DSP.tau*reading.hz)<=10
                    else {throw ClockDeskew.Reject.repeatability}
                    data.append((try DeskProbeChain.origin(file,slot),reading))
                }
            }
            return try open ? nil:ClockDeskew.Measurement(data)
        } catch is DSP.Failure {throw rejected}
    }

    private static func requireQuiet(_ x:[[Double]],near hz:Double) throws {
        for k in [0,2] {
            do {
                _=try DSP.measure([x[k],x[k+1]],near:hz)
                throw validation
            } catch DSP.Failure.weak { }
        }
    }

    private struct Fit {
        let alignment:DSP.Alignment?
        let pairs:[DSP.Pair]
        let centers:[Double]
        let third:DSP.ThirdHarmonic?
        let hz:Double
        func apply(_ slot:Int, _ origin:DSP.Origin?, _ x:[[Double]],
                   using prior:DSP.Reading?=nil,reference:Bool,repeatPulse:Bool=false) throws -> (Segment,[[Double]]) {
            let delay:Double
            if let alignment,let origin {delay=try alignment.delay(at:origin)}
            else if alignment==nil && origin==nil {delay=0}
            else {throw invalid}
            let filter:DSP.Transform
            do {filter=try DSP.Transform(pairs:pairs,delayPS:delay,third:third)}
            catch is DSP.Failure where third?.fifth != nil {throw fifthRejected}
            let range=filter.valid(x[0].count)
            let out=try filter.apply(x,range:range,centers:centers)
            if hz==PulsePilot.hz {
                guard third==nil,origin != nil,alignment?.calibrationHz==hz else {throw invalid}
                let rails=x.map {a in a.reduce(0){$0 + ($1<=(-512) || $1>=511 ? 1:0)}}
                var s=Segment(segment:slot+1,timing:origin,appliedDelayPS:delay,firstGroup:range.lowerBound,
                              groups:range.count,before:nil,after:nil,railCounts:rails,
                              imageBeforeDBc:[],imageAfterDBc:[],phaseBeforeDeg:nil,phaseAfterDeg:nil,
                              third:nil,fifth:nil,fifthShares:nil,spectrum:nil)
                if reference || repeatPulse {
                    let a=try PulsePilot.measure(x)
                    let b=try PulsePilot.measure(out,raw:false)
                    if reference {
                        guard abs(b.relativePS)<=20,b.pairs.allSatisfy({
                            abs(log($0.oddOverEven))<0.02 && abs($0.skewPS)<15 && abs($0.oddMinusEvenCode)<1.5
                        }) else {throw validation}
                    }
                    s.pulseBefore=a;s.pulseAfter=b
                }
                return (s,out)
            }
            // A DUT may be static, impulsive or unrelated to the pilot.
            // Its spectrum must never determine or override the correction.
            // Only attach tone metrics when both estimates are meaningful.
            var before:DSP.Reading?,after:DSP.Reading?
            do {
                let a=try prior ?? DSP.measure(x,near:hz)
                let b=try DSP.measure(out,near:hz,raw:false)
                let stable=abs(a.hz/hz-1)<0.001 && abs(b.hz/a.hz-1)<0.0001 &&
                    b.pairs.count==pairs.count && b.pairs.allSatisfy({
                        abs(log($0.oddOverEven))<0.02 && abs($0.skewPS)<15 &&
                        abs($0.oddMinusEvenCode)<1.5
                    })
                if !stable && reference {throw validation}
                if stable {before=a;after=b}
            } catch is DSP.Failure {
                if reference {throw rejected}
            }
            var extra:HarmonicResult?
            if let third,let before {
                do {
                    let measured=try DSP.ThirdHarmonic.measure(x,base:before)
                    guard abs(measured.hz/third.frequencyHz-1)<0.001 else {throw DSP.Failure.unstable}
                    let fixed=try DSP.measure(out,near:measured.hz,raw:false)
                    extra=try HarmonicResult(measured,fixed,reference:reference)
                } catch is DSP.Failure {
                    if reference {throw thirdRejected}
                }
            }
            var edge:HarmonicResult?
            if let fifth=third?.fifth,let before,extra != nil {
                do {
                    let measured=try DSP.FifthHarmonic.measure(x,base:before)
                    guard abs(measured.hz/fifth.frequencyHz-1)<0.001 else {throw DSP.Failure.unstable}
                    let fixed=try DSP.measure(out,near:measured.hz,raw:false)
                    edge=try HarmonicResult(measured,fixed,reference:reference,fifth:true)
                } catch is DSP.Failure {
                    if reference {throw fifthRejected}
                }
            }
            var spectrum:SpectralCheck?
            if before != nil {
                let tones=[hz]+[extra?.hz,edge?.hz].compactMap{$0}
                do {
                    let raw=try DSP.Spectrum.measure(x,frequencies:tones)
                    let corrected=try DSP.Spectrum.measure(out,frequencies:tones)
                    if let a=raw[0].phaseDeg,let b=corrected[0].phaseDeg {
                        let difference=(b-a) * .pi/180+DSP.tau*hz*delay*1e-12
                        guard abs(DSP.wrap(difference))<0.5 * .pi/180,!reference || abs(b)<1.5
                        else {throw DSP.Failure.unstable}
                    }
                    if extra != nil {
                        guard !reference || (raw[1].peakCode.allSatisfy({$0>=3.5}) &&
                                             corrected[1].imageDBc.allSatisfy({$0 <= -45}))
                        else {throw thirdRejected}
                        extra?.spectrum=SpectralCheck(before:raw[1],after:corrected[1])
                    }
                    if edge != nil {
                        let accepted=raw[2].peakCode.allSatisfy{$0>=0.95} &&
                            zip(raw[2].imageDBc,corrected[2].imageDBc).allSatisfy{HarmonicResult.fifthPass($0,$1)}
                        guard !reference || accepted else {throw fifthRejected}
                        edge?.spectrum=SpectralCheck(before:raw[2],after:corrected[2])
                    }
                    spectrum=SpectralCheck(before:raw[0],after:corrected[0])
                } catch is DSP.Failure {
                    if reference {throw validation}
                    // Never advertise pilot metrics for an incoherent DUT.
                    before=nil;after=nil;extra=nil;edge=nil
                }
            }
            let rails=x.map {a in a.reduce(0){$0 + ($1<=(-512) || $1>=511 ? 1:0)}}
            func image(_ x:DSP.Reading?)->[Double] {
                guard let x else {return []}
                return x.pairs.map{$0.imageDBc(x.hz)}
            }
            let summary=Segment(segment:slot+1,timing:origin,appliedDelayPS:delay,
                    firstGroup:range.lowerBound,groups:range.count,before:before,after:after,railCounts:rails,
                    imageBeforeDBc:image(before),imageAfterDBc:image(after),
                    phaseBeforeDeg:before?.relativePhaseRad.map{$0*180 / .pi},
                    phaseAfterDeg:after?.relativePhaseRad.map{$0*180 / .pi},third:extra,fifth:edge,
                    fifthShares:third?.fifth==nil ? nil:filter.filters.compactMap(\.fifthShare),spectrum:spectrum)
            return (summary,out)
        }
    }

    /// Learn only from the beginning of the reference recording. None of
    /// the validation, split-node or probe-swap segments affect the fit.
    /// Require agreement between the per-lane quadrature fit and an
    /// actual cross spectrum, with no missing or clipped segments.
    private static func phases(_ segments:[Segment]) throws -> [Double] {
        try segments.map { segment in
            guard let phase=segment.spectrum?.after.phaseDeg,
                  let q=segment.phaseAfterDeg,
                  segment.railCounts==[0,0,0,0],
                  abs(DSP.wrap((q-phase) * .pi/180))<0.5 * .pi/180
            else {throw DSP.Failure.unstable}
            return phase
        }
    }

    /// Fit the two plateaux and the local transition response on two
    /// segments of group 4 only. A return to PFI 1 can report drift, but
    /// cannot modify the coefficients used by either export or replay.
    private static func pulseAnalysis(_ source:Source,chain:DeskProbeChain,
                                      progress:(Int,Int)->Void) throws -> Report {
        guard let proof=chain.note.oscillator,proof.verifiedAgainstPilot,
              proof.observations.count==3,proof.observations.allSatisfy({$0.hz==PulsePilot.hz})
        else {throw invalid}
        let ref=try chain.references()
        guard ref.quiet.file.header.source.pulseClock,ref.same.file.header.source.pulseClock else {throw invalid}
        let quiet=try Source(.joint(ref.quiet.file,0),input:0)
        let pilot=try Source(.joint(ref.same.file,0),input:0)
        let same=source.digest==pilot.digest
        let total=4+2+4+(same ? 0:4)
        var done=0
        func tick() {done+=1;progress(done,total)}
        var openMeans=[[Double]]()
        try quiet.scan(Array(0..<4)) {_,x in
            try PulsePilot.open(x)
            openMeans.append(x.map { lane in
                var mean=0.0
                vDSP_meanvD(lane,1,&mean,vDSP_Length(lane.count))
                return mean
            })
            tick()
        }
        var training=[PulsePilot.Reference]()
        try pilot.scan([0,1]) {slot,x in
            training.append((try ref.same.origin(slot),try PulsePilot.measure(x)))
            tick()
        }
        let alignment=try PulsePilot.alignment(training)
        let centers=zip(training[0].1.centers,training[1].1.centers).map {($0+$1)/2}
        let fit=Fit(alignment:alignment,pairs:alignment.pairs,centers:centers,third:nil,hz:PulsePilot.hz)
        func corrected(_ input:Source,reference:Bool) throws -> [Segment] {
            guard let link=input.note else {throw invalid}
            var result=[Segment]()
            try input.scan(Array(0..<4)) {slot,x in
                let (s,_)=try fit.apply(slot,link.origin(slot),x,reference:reference,
                                        repeatPulse:link.file.header.source.pulseClock)
                result.append(s)
                tick()
            }
            return result
        }
        let baseline=try corrected(pilot,reference:true)
        let held=Array(baseline.suffix(2))
        let values=try same ? baseline:corrected(source,reference:false)
        guard done==total,held.count==2 else {throw validation}
        return Report(format:"ScopeDesk.Interleave.4",fileSHA256:source.digest,
                      referenceSHA256:pilot.digest,controlSHA256:quiet.digest,inputs:source.inputs,
                      nominalHz:PulsePilot.hz,spectralMethod:PulsePilot.method,phaseTraceMethod:nil,
                      hardwareClockAdjusted:true,clockEvidence:proof,referenceHz:PulsePilot.hz,
                      trainingSegments:[1,2],referenceHoldout:held,reviewWiring:chain.note.declaredWiring,
                      reversal:nil,repeatedReference:nil,alignment:alignment,corrections:alignment.pairs,
                      thirdHarmonic:nil,centers:centers,
                      levels:source.levels(openMeans,pairs:alignment.pairs,centers:centers),
                      segments:values,simulated:false)
    }

    static func analyze(_ recording:SD200Recording,input:Int=0,hz requested:Double?=nil,
                        branch:Int=0,pilot:SD200Recording?=nil,useThird:Bool=false,useFifth:Bool=false,progress:(Int,Int)->Void={_,_ in}) throws -> Report {
        let source=try Source(recording,input:input)
        if let chain=source.note,chain.note.oscillator?.observations.first?.hz==PulsePilot.hz {
            guard branch==0,!useThird,!useFifth,pilot==nil,requested==nil || requested==PulsePilot.hz else {throw invalid}
            do {
                try chain.validateClockHistory()
                return try pulseAnalysis(source,chain:chain,progress:progress)
            } catch is DSP.Failure {throw pulseRejected}
        }
        let hz=requested ?? ClockDeskew.nominalHz
        guard (2e6...500e6).contains(hz),(-8...8).contains(branch) else {throw invalid}
        guard !useThird || DSP.ThirdHarmonic.supported.contains(hz) else {throw thirdRejected}
        guard !useFifth || (useThird && DSP.FifthHarmonic.supported.contains(hz)) else {throw fifthRejected}
        do {
            var control:String?
            var forward:Source?
            var openMeans=[[Double]]()
            let reference:Source
            let training:Int
            var done=0
            let total:Int
            if let chain=source.note {
                guard pilot==nil else {throw invalid}
                if chain.note.oscillator != nil {
                    guard hz==ClockDeskew.nominalHz else {throw invalid}
                    try chain.validateClockHistory()
                }
                let ref=try chain.references()
                control=ref.quiet.file.fileSHA256
                reference=try Source(.joint(ref.same.file,0),input:0)
                training=2
                if chain.note.declaredWiring==DeskClockEvidence.swap {
                    let prior=try chain.previous()
                    guard prior.note.declaredWiring==DeskClockEvidence.split else {throw DeskProbeChain.invalid}
                    forward=try Source(.joint(prior.file,0),input:0)
                }
                let extra=forward?.count ?? 0
                total=4+training+reference.count+extra+(source.digest==reference.digest ? 0:source.count)
                let quiet=try Source(.joint(ref.quiet.file,0),input:0)
                try quiet.scan(Array(0..<quiet.count)) { _,x in
                    try requireQuiet(x,near:hz)
                    openMeans.append(x.map { lane in
                        var mean=0.0
                        vDSP_meanvD(lane,1,&mean,vDSP_Length(lane.count))
                        return mean
                    })
                    done+=1;progress(done,total)
                }
            } else {
                guard branch==0 else {throw invalid}
                if let pilot {
                    reference=try Source(pilot,input:input)
                    guard source.compatible(with:reference) else {throw DeskProbeChain.invalid}
                } else {reference=source}
                guard reference.count>=2 else {throw multiRequired}
                training=1
                total=training+reference.count+(source.digest==reference.digest ? 0:source.count)
            }
            var rows=[DSP.Reading](),high=[DSP.Reading](),fifth=[DSP.Reading](),joint=[(DSP.Origin,DSP.Reading)]()
            try reference.scan(Array(0..<training)) { slot,x in
                let value=try DSP.measure(x,near:hz)
                if useThird {
                    do {high.append(try DSP.ThirdHarmonic.measure(x,base:value))}
                    catch is DSP.Failure {throw thirdRejected}
                }
                if useFifth {
                    do {fifth.append(try DSP.FifthHarmonic.measure(x,base:value))}
                    catch is DSP.Failure {throw fifthRejected}
                }
                if let note=reference.note {joint.append((try note.origin(slot),value))}
                rows.append(value)
                done+=1;progress(done,total)
            }
            let alignment=try joint.isEmpty ? nil:DSP.Alignment.fit(joint,branch:branch)
            let pairs=alignment?.pairs ?? rows[0].pairs
            let centers=pairs.indices.map {k in rows.reduce(0){$0+$1.commonCode[k]}/Double(training)}
            let referenceHz=alignment?.calibrationHz ?? rows[0].hz
            let band:DSP.ThirdHarmonic?
            do {
                band=try useThird ? DSP.ThirdHarmonic(baseHz:referenceHz,training:high,primary:pairs,
                                                     fifthTraining:useFifth ? fifth:nil):nil
            } catch is DSP.Failure {throw useFifth ? fifthRejected:thirdRejected}
            let fit=Fit(alignment:alignment,pairs:pairs,centers:centers,third:band,hz:referenceHz)
            func check(_ target:Source,reference:Bool) throws -> [Segment] {
                var results=[Segment]()
                try target.scan(Array(0..<target.count)) {slot,x in
                    let first=reference && slot<training ? rows[slot]:nil
                    let (segment,_)=try fit.apply(slot,target.note?.origin(slot),x,using:first,reference:reference)
                    if reference,alignment != nil {
                        guard let phase=segment.phaseAfterDeg,abs(phase)<1.5 else {throw validation}
                    }
                    results.append(segment)
                    done+=1;progress(done,total)
                }
                return results
            }
            let baseline=try check(reference,reference:true)
            let application=try source.digest==reference.digest ? baseline:check(source,reference:false)
            let holdout=Array(baseline.dropFirst(training))
            let label=source.note?.note.declaredWiring
            var reversal:DSP.Reversal?
            var repeated:DSP.Reversal.Direction?
            if let forward {
                let first=try check(forward,reference:false)
                do {
                    let f=try DSP.Reversal.Direction(forward.digest,phases(first))
                    let r=try DSP.Reversal.Direction(source.digest,phases(application))
                    reversal=try DSP.Reversal(forward:f,reverse:r,reference:reference.digest,
                                              holdout:phases(holdout),hz:fit.hz)
                } catch is DSP.Failure {
                    // A pair of arbitrary DUT records is still viewable.
                    // The report explicitly marks the requested check unavailable.
                }
            } else if label==DeskClockEvidence.again {
                repeated=try? DSP.Reversal.Direction(source.digest,phases(application))
            }
            guard !holdout.isEmpty,done==total else {throw validation}
            return Report(format:useFifth ? "ScopeDesk.Interleave.3":useThird ? "ScopeDesk.Interleave.2":"ScopeDesk.Interleave.1",
                          fileSHA256:source.digest,referenceSHA256:reference.digest,controlSHA256:control,
                          inputs:source.inputs,nominalHz:hz,phaseTraceMethod:alignment==nil ? nil:"Hann-8192-16",
                          hardwareClockAdjusted:source.note?.note.oscillator != nil,
                          clockEvidence:source.note?.note.oscillator,referenceHz:fit.hz,trainingSegments:Array(1...training),
                          referenceHoldout:holdout,reviewWiring:label,reversal:reversal,repeatedReference:repeated,
                          alignment:alignment,corrections:pairs,thirdHarmonic:band,centers:centers,
                          levels:source.levels(openMeans,pairs:pairs,centers:centers),
                          segments:application,simulated:recording.provenance?.simulated ?? true)
        } catch is DSP.Failure {throw rejected}
    }

    /// A full-resolution page. The input to the filter includes both adjacent
    /// pages. Trim only at the two physical ends of the acquisition.
    static func frame(_ recording:SD200Recording,_ report:Report,slot:Int,page:Int,
                      display:Display = .codes) throws -> ScopeFrame {
        guard report.displays.contains(display) else {throw invalid}
        guard report.segments.indices.contains(slot),(1...recording.pages).contains(page),
              let input=report.inputs.first?.last?.wholeNumberValue else {throw invalid}
        let s=try Source(recording,input:input)
        guard s.digest==report.fileSHA256,s.inputs==report.inputs,
              s.count==report.segments.count else {throw invalid}
        let r=report.segments[slot]
        let t=try DSP.Transform(pairs:report.corrections,delayPS:r.appliedDelayPS,third:report.thirdHarmonic)
        let valid=t.valid(FullAnalogRecord.groups)
        guard valid.lowerBound==r.firstGroup,valid.count==r.groups,r.segment==slot+1 else {throw invalid}
        let first=(page-1)*FullAnalogFile.pageSize
        let range=valid.clamped(to:first..<(first+FullAnalogFile.pageSize))
        guard !range.isEmpty else {throw invalid}
        var traces=[String:[Double]]()
        let need=try t.inputRange(for:range,count:FullAnalogRecord.groups)
        let local=(range.lowerBound-need.lowerBound)..<(range.upperBound-need.lowerBound)
        try s.scan([slot],groups:need) {_,x in
            let y=try t.apply(x,range:local,centers:report.centers)
            for (k,name) in report.inputs.enumerated() {
                var trace=[Double]()
                trace.reserveCapacity(range.count*2)
                let scale=try report.levels?[k].coefficients(display) ?? (gain:1.0,offset:0.0)
                for i in 0..<range.count {
                    trace.append(y[2*k][i]*scale.gain+scale.offset)
                    trace.append(y[2*k+1][i]*scale.gain+scale.offset)
                }
                traces[name]=trace
            }
        }
        let start=timeOffset(recording,slot:slot,group:range.lowerBound)
        let label=L("Corrected ADC · {0} · segment {1} · page {2}",report.inputs.joined(separator:" + "),slot+1,page)
        var info=["fileSHA256":s.digest,"referenceSHA256":report.referenceSHA256,
                  "timingMode":"nominal","simulated":String(report.simulated),
                  "encoding":"fractionalCode","timebaseVerified":"false","relativeDelayVerified":"false",
                  "voltageVerified":"false","calibrated":"false","hardwareClockAdjusted":String(report.hardwareClockAdjusted),
                  "delayPS":String(r.appliedDelayPS),"referenceHz":String(report.referenceHz),"railSamples":String(r.railCounts.reduce(0,+)),
                  "timeOrigin":fineTime(recording,slot:slot)==nil ? "referenceGroup":"analogTDC"]
        try Level.describe(&info,display:display,third:report.thirdHarmonic,levels:report.levels,control:report.controlSHA256)
        let title=display == .codes ? label:label+" · "+display.title
        return try ScopeFrame(channels:report.inputs,values:traces,unit:display.unit,startS:start,intervalS:4e-10,
                              source:title,first:range.lowerBound*2,
                              metadata:.init(format:"SD200-FIR",origin:report.simulated ? "simulation":"derived",
                                             record:slot+1,records:s.count,totalSamples:FullAnalogRecord.groups*2,details:info))
    }
}

extension DeskAperture {
    struct Arrays:Encodable {
        let format:String
        let dtype="<f4",unit="ADC code"
        let intervalS=4e-10
        let report:Report
        struct File:Codable,Sendable {
            let file:String
            let segment:Int
            let firstTimeS:Double
            let tdcFractionOfGroup:Double?
            let shape:[Int]
            let sha256:String
        }
        let arrays:[File]

        static func header(_ shape:[Int]) throws -> Data {
            guard shape.count==2 else {throw invalid}
            let dict="{'descr': '<f4', 'fortran_order': False, 'shape': (\(shape[0]), \(shape[1])), }"
            guard dict.utf8.count<118 else {throw invalid}
            var header=Data([0x93,78,85,77,80,89,1,0,118,0])
            header.append(contentsOf:dict.utf8)
            header.append(Data(repeating:32,count:127-header.count))
            header.append(10)
            return header
        }
    }

    static func fineTime(_ recording:SD200Recording,slot:Int)->Double? {
        let records:[FullAnalogRecord]
        switch recording {
        case .joint(let f,_):records=f.checks.recordsA
        case .input(let f,_):records=f.records
        case .passive(let f,_):records=f.records
        default:return nil
        }
        guard records.indices.contains(slot) else {return nil}
        return records[slot].timing?.groupFraction
    }

    static func timeOffset(_ recording:SD200Recording,slot:Int,group:Int)->Double {
        let sub=fineTime(recording,slot:slot) ?? 0
        return (Double(group-recording.pretriggerGroups)-sub)*8e-10
    }

    /// Full-rate, floating-point samples. Keep a separate file per segment:
    /// different coarse reference offsets may leave different valid lengths.
    static func export(_ recording:SD200Recording,_ report:Report,to destination:URL) throws -> Arrays {
        guard let input=report.inputs.first?.last?.wholeNumberValue else {throw invalid}
        let s=try Source(recording,input:input)
        guard s.digest==report.fileSHA256,s.inputs==report.inputs,
              s.count==report.segments.count else {throw invalid}
        let message=ScopeError(L("Select a new .pxphase folder. Existing files are kept."))
        return try SD200ArrayIO.publish(destination,suffix:"pxphase",error:message) { root in
            var entries=[Arrays.File]()
            try s.scan(Array(0..<s.count)) {slot,x in
                let r=report.segments[slot]
                let filter=try DSP.Transform(pairs:report.corrections,delayPS:r.appliedDelayPS,third:report.thirdHarmonic)
                let valid=filter.valid(x[0].count)
                guard r.segment==slot+1,valid.lowerBound==r.firstGroup,valid.count==r.groups else {throw invalid}
                let y=try filter.apply(x,range:valid,centers:report.centers)
                let channels=y.count/2
                let shape=[r.groups*2,channels]
                let name="segment-\(slot+1).npy"
                let header=try Arrays.header(shape)
                var sha=SHA256()
                try SD200ArrayIO.write(root.appendingPathComponent(name)) { handle in
                    sha.update(data:header)
                    try handle.write(contentsOf:header)
                    for i in stride(from:0,to:r.groups,by:16384) {
                        try Task.checkCancellation()
                        let count=min(16384,r.groups-i)
                        var bytes=Data(count:count*channels*8)
                        bytes.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                            let out=raw.bindMemory(to:UInt32.self)
                            for j in 0..<count {
                                for k in 0..<channels {
                                    out[2*j*channels+k]=Float(y[2*k][i+j]).bitPattern.littleEndian
                                    out[(2*j+1)*channels+k]=Float(y[2*k+1][i+j]).bitPattern.littleEndian
                                }
                            }
                        }
                        sha.update(data:bytes)
                        try handle.write(contentsOf:bytes)
                    }
                }
                let time=timeOffset(recording,slot:slot,group:r.firstGroup)
                entries.append(.init(file:name,segment:slot+1,firstTimeS:time,
                                     tdcFractionOfGroup:fineTime(recording,slot:slot),shape:shape,
                                     sha256:sha.finalize().map{String(format:"%02x",$0)}.joined()))
            }
            let version=report.pulse ? "4":report.thirdHarmonic?.fifth != nil ? "3":report.thirdHarmonic==nil ? "1":"2"
            return Arrays(format:"SD200-FIR-"+version,report:report,arrays:entries)
        }
    }

    static func cli(_ args:[String],pilot:URL?=nil) throws -> Data {
        var arguments=args
        let useFifth=arguments.last=="--fifth"
        let useThird=useFifth || arguments.last=="--third"
        if useThird {arguments.removeLast()}
        let display:Display
        switch arguments.last {
        case "--mv":display = .input
        case "--open-mv":display = .relative
        case "--tip10-mv":display = .tip10
        default:display = .codes
        }
        if display != .codes {
            arguments.removeLast()
            guard arguments.count==6 else {throw invalid}
        }
        guard [3,4,5,6].contains(arguments.count),
              let input=Int(arguments[1]),String(input)==arguments[1],(0...1).contains(input),
              let f=Double(arguments[2]),f==PulsePilot.hz || (2e6...500e6).contains(f) else {throw invalid}
        let source=try SD200Recording.open(URL(fileURLWithPath:arguments[0]))
        var branch=0
        if arguments.count>=4 {
            guard let n=Int(arguments[3]),String(n)==arguments[3],(-8...8).contains(n) else {throw invalid}
            branch=n
        }
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        let report=try analyze(source,input:input,hz:f,branch:branch,pilot:try pilot.map{try SD200Recording.open($0)},useThird:useThird,useFifth:useFifth)
        var data:Data
        switch arguments.count {
        case 6:
            guard let slot=Int(arguments[4]),slot>=1,slot<=report.segments.count,
                  let page=Int(arguments[5]) else {throw invalid}
            return try frame(source,report,slot:slot-1,page:page,display:display).csv()
        case 5:data=try encoder.encode(export(source,report,to:URL(fileURLWithPath:arguments[4])))
        default:data=try encoder.encode(report)
        }
        data.append(10)
        return data
    }
}
