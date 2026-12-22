import Foundation

/// Two read-only inputs: a checked full-rate recording or the first failure
/// publication from DriverKit. Never reopen the user client for a trace.
struct SD200EdgeTimeline {
    struct Point: Equatable {
        let index, elapsedUS, state, status, completed, position: Int
        let biasMV: Double

        var total=2
        var expected: Int { index<3 ? 0:1+(index-3)/6 }
        var matches: Bool { completed==expected && state==(expected==total ? 10:5) }
    }

    let trigger: FullTriggerChoice
    let rangeMV: Int
    let points: [Point]
    let stopped: Bool

    var earlyReturn: Int? {
        guard stopped, let last=points.last, (5...8).contains(last.index),
              points.dropLast().allSatisfy(\.matches), last.state==10, last.status==0xc03,
              last.completed==2, last.position==0 else { return nil }
        return last.index-4
    }

    // These are the requested internal excursions of the selected input,
    // not DAC readbacks. The other input is moved at checkpoint 2.
    private static func bias(_ i:Int, version:Int, mv:Int, rising:Bool) -> Double {
        let small = version>=104 && (mv==2000 || mv==5000)
        let steps = version>=105 && mv==2000 ? [0.0275,-0.025,-0.075] :
            small ? [0.05,-0.0125,-0.075] : [0.0625,-0.025,-0.0875]
        let signedSpan=Double(rising ? mv:-mv)
        switch i {
        case 0...2,8: return -signedSpan/8
        case 5...7: return signedSpan*steps[i-5]
        default: return signedSpan/8
        }
    }

    private init?(choice:FullTriggerChoice, mv:Int, version:Int, count:Int, stopped:Bool,
                  read:(Int) -> (Int,Int,Int,Int,Int)?) {
        guard (97...SD200Target.versionNumber).contains(version),
              TomicProfile.allowsTestRange(mv,version:version),
              (1...10).contains(count), stopped || count==10 else { return nil }
        var trace=[Point]()
        for i in 0..<count {
            guard let (us,state,status,done,pos)=read(i), (0..<300000).contains(us),
                  (0...16).contains(state), UInt32(exactly:status) != nil,
                  (0...2).contains(done), UInt32(exactly:pos) != nil, pos%8==0 else { return nil }
            let point=Point(index:i,elapsedUS:us,state:state,status:status,completed:done,position:pos,
                            biasMV:Self.bias(i,version:version,mv:mv,rising:choice.rising))
            guard stopped && i==count-1 || point.matches else { return nil }
            if let last=trace.last {
                guard us-last.elapsedUS >= (i==1 || i==4 ? 2000:30000) else { return nil }
            }
            trace.append(point)
        }
        self.rangeMV=mv
        self.trigger=choice
        self.points=trace
        self.stopped=stopped
    }

    init?(file:BurstFile) {
        guard file.source.receipt.first.flatMap({ BurstLayout(word:$0)?.count })==file.records.count else {return nil}
        self.init(burst:file.source.receipt,trigger:file.source.trigger,version:file.source.table.version)
    }

    init?(shared file:PairedAnalogFile) {
        let source=file.header.source
        guard let steps=source.stepLayout,source.a.words.count==steps.words,
              file.checks.recordsA.count==steps.count,file.checks.spacings.count==steps.count*(steps.count-1)/2,
              let trigger=file.checks.burstTrigger else {return nil}
        self.init(burst:Array(source.a.words[32..<steps.tail]),trigger:trigger,version:source.a.table.version)
    }

    private init?(burst v:[UInt64],trigger:FullTriggerChoice,version:Int) {
        guard let first=v.first,let layout=BurstLayout(word:first),layout.words==v.count,
              Int(first&0xffff_ffff)-0x51600000+5==version,
              let preset=TomicFrontPreset(encoded:v[2]>>32,api:first&0xffff_ffff),!preset.split,
              version>=254 || preset.field==1000,trigger.allowed(rangeMV:preset.rangeMV) else {return nil}
        var trace=[Point]()
        for i in 0..<layout.points {
            let n=24+i*2
            // Trigger at 3 and every sixth observation thereafter. Each nonfinal trigger has a
            // quiet observation and a four-step reverse transition.
            let local=i<3 ? i:3+(i-3)%6
            let mv=Self.bias(local,version:version,mv:preset.rangeMV,rising:trigger.rising)
            let point=Point(index:i,elapsedUS:Int(v[n]&0xffff_ffff),state:Int(v[n+1]&0xffff),
                status:Int(v[n+1]>>32),completed:Int((v[n+1]>>16)&0xffff),
                position:Int(v[n]>>32),biasMV:mv,total:layout.count)
            guard point.matches else {return nil}
            trace.append(point)
        }
        self.rangeMV=preset.rangeMV
        self.trigger=trigger
        self.points=trace
        self.stopped=false
    }

    init?(file:FullAnalogFile) {
        self.init(source:file.source)
    }

    init?(source:FullAnalogSource) {
        let edge=source.edge, trace=edge.trace
        guard edge.passed, edge.test == .edge, let mv=edge.rangeMV, edge.checkpointCount==10,
              trace.count==45, let choice=edge.fullChoice else { return nil }
        self.init(choice:choice,mv:mv,version:source.table.version,count:10,stopped:false) { i in
            let base=i*4
            guard let us=Int(exactly:trace[base+1]), let pos=Int(exactly:trace[base+2]),
                  let done=Int(exactly:trace[base+3]) else { return nil }
            return (us,Int(trace[base]&0xffffffff),Int(trace[base]>>32),done,pos)
        }
    }

    init?(failure p:[String:Int]) {
        guard let v=p["ProbeVersion"], v>=102, p["FastPhase"]==5, p["FastFailure"]==3,
              p["FastControl"] != nil, p["FastControl"] != 0, p["FastReady"]==0,
              p["FastTransfers"]==0, p["FastEventBytes"]==0, p["FastRetained"]==0,
              p["FastPCIRestored"]==1, p["PCICommand"]==0, p["FastFrontReturned"]==1,
              let key=p["FastChoice"], let choice=FullTriggerChoice(key:key),
              choice.input==p["FastInput"], (choice.rising ? 1:0)==p["FastRising"],
              let mv=p["AnalogRangeMV"], let count=p["FastControlPoints"],
              (1...10).contains(count), p.keys.filter({$0.hasPrefix("FastPoint")}).count==count*5
        else { return nil }
        self.init(choice:choice,mv:mv,version:v,count:count,stopped:true) { i in
            let prefix="FastPoint"+String(i)
            guard let us=p[prefix+"US"], let state=p[prefix+"State"], let status=p[prefix+"Status"],
                  let done=p[prefix+"Done"], let pos=p[prefix+"Position"] else { return nil }
            return (us,state,status,done,pos)
        }
    }
}

/// Archive evidence and a digest covering all of its pages.
struct SD200RecordOrigin: Encodable {
    let provenance:FullRecordProvenance
    let fileSHA256:String
    let recordsPerCard, totalReferences:Int

    init?(_ item:SD200Recording) {
        guard let origin=item.provenance,let list=SD200TriggerList(item),
              origin.displayOrigin==list.source,
              list.events.count==list.sections.count*origin.cards.count else {return nil}
        provenance=origin
        fileSHA256=list.fileSHA256
        recordsPerCard=list.sections.count
        totalReferences=list.events.count
    }
}

/// An index of the event journal in one validated file. Absolute counters
/// are local to each card. Subtract before any conversion to floating point.
struct SD200TriggerList {
    struct Entry {
        let section,card:String
        let start,reference,elapsed:UInt64
        let previous:UInt64?
        let corrected:AnalogTiming.Interval?
        let holdoff:Int
        let first,before:Int
        let fineNumerator,fineDenominator:Int?
        var nominalIntervalNS:Double? {
            corrected?.nominalNS ?? previous.map {Double($0)*6.4}
        }
        var excessTicks:UInt64? {
            guard let previous,holdoff>0,previous>=UInt64(holdoff) else {return nil}
            return previous-UInt64(holdoff)
        }
    }
    let fileSHA256:String
    let source:String
    let sections:[String]
    let events:[Entry]
    let selected:String
    var paired:Bool {events.count==2*sections.count}

    init?(_ item:SD200Recording) {
        var rows=[Entry]()
        var hash:String,origin:String
        let labels=item.sections
        func digest(_ value:Data)->String {
            value.map {String(format:"%02x",$0)}.joined()
        }
        func add(_ events:[FullAnalogRecord],_ card:String,_ hold:InputHoldoff = .off)->Bool {
            guard let first=events.first,events.count==labels.count,
                  ["A","B"].contains(card),[1,2,4,8,16].contains(events.count) else {return false}
            let fine=events.map(\.timing)
            // A local software reference and the listening card have coarse
            // timestamps only. Do not borrow the other card's fine field.
            let readings=AnalogTiming.readings(fine)
            guard readings != nil || fine.allSatisfy({$0==nil}) else {return false}
            for (i,e) in events.enumerated() {
                guard e.start>0,e.start<e.reference,e.reference<1<<61,
                      e.timing==nil || e.timing?.referenceTicks==e.reference,
                      i==0 || e.start>events[i-1].reference else {return false}
                let gap=i==0 ? nil:e.reference-events[i-1].reference
                if let gap, gap<UInt64(hold.ticks) {return false}
                rows.append(Entry(section:labels[i],card:card,start:e.start,reference:e.reference,
                                  elapsed:e.reference-first.reference,previous:gap,
                                  corrected:readings?[i].sincePrevious,holdoff:hold.ticks,
                                  first:e.first,before:e.origin.before,
                                  fineNumerator:e.timing?.groupNumerator,fineDenominator:e.timing?.groupDenominator))
            }
            return true
        }
        switch item {
        case .joint(let f,_):
            guard add(f.checks.recordsA,"A",f.checks.input?.holdoff ?? .off),
                  add(f.checks.recordsB,"B") else {return nil}
            hash=f.fileSHA256
            origin=f.header.source.source
        case .input(let f,_):
            guard let wait=f.source.receipt.first.flatMap(InputWait.init(marker:)),
                  add(f.records,f.source.card,wait.holdoff) else {return nil}
            hash=digest(f.sourceDigest)
            origin=f.source.source
        case .burst(let f,_):
            guard add(f.records,f.source.card) else {return nil}
            hash=digest(f.sourceDigest)
            origin=f.source.source
        case .fast(let f,_):
            guard add(f.records,f.source.card) else {return nil}
            hash=digest(f.sourceDigest)
            origin=f.source.source
        case .passive(let f,_):
            guard add(f.records,f.source.card) else {return nil}
            hash=digest(f.sourceDigest)
            origin=f.source.source
        case .manual(let f,_):
            guard add(f.records,f.source.card) else {return nil}
            hash=digest(f.sourceDigest)
            origin=f.source.source
        case .returnStep(let f,_):
            guard add(f.records,f.source.card) else {return nil}
            hash=digest(f.sourceDigest)
            origin=f.source.local.source
        case .edge,.short,.long,.stream,.duo: return nil
        }
        guard ["directDMA","fixture"].contains(origin),hash.count==64,
              labels.contains(item.section),Set(labels).count==labels.count else {return nil}
        sections=labels
        fileSHA256=hash
        guard let evidence=item.provenance,evidence.encodedOrigin==origin else {return nil}
        source=evidence.displayOrigin
        selected=item.section
        events=labels.flatMap {section in rows.filter {$0.section==section}}
    }

    /// Keep integer counts and exact sub-tick fractions alongside the
    /// nominal nanoseconds. A blank interval means no prior trigger.
    func csv()->String {
        let header="record,card,start_ticks,reference_ticks,since_first_ticks,previous_ticks,tdc_whole_ticks,tdc_numerator,tdc_denominator,nominal_interval_ns,holdoff_ticks,above_holdoff_ticks,source,timebase_verified,file_sha256"
        var lines=[header]
        for e in events {
            let t=e.corrected
            var fields=[e.section,e.card,String(e.start),String(e.reference),String(e.elapsed)]
            fields.append(e.previous.map(String.init) ?? "")
            fields.append(t.map {String($0.wholeTicks)} ?? "")
            fields.append(t.map {String($0.numerator)} ?? "")
            fields.append(t.map {String($0.denominator)} ?? "")
            fields.append(e.nominalIntervalNS.map {String($0)} ?? "")
            fields.append(e.holdoff==0 ? "":String(e.holdoff))
            fields.append(e.excessTicks.map(String.init) ?? "")
            fields += [source,"false",fileSHA256]
            lines.append(fields.joined(separator:","))
        }
        return lines.joined(separator:"\n")+"\n"
    }
}

/// A time axis made from the groups actually retained by the DMA reader.
/// The epoch is the first retained group on each card separately. The
/// host's arm timer has no common epoch with the per-card event counters.
struct SD200SavedWindows: Encodable, Equatable {
    struct Window: Encodable, Equatable {
        let section: String
        let firstGroup, endGroupExclusive, referenceGroup: Int
        let gapBeforeGroups: Int?
        let fineNumerator, fineDenominator: Int?
    }
    struct Card: Encodable, Equatable {
        let card: String
        let spanGroups, savedGroups, unsavedGroups, holdoffTicks: Int
        let records: [Window]

        func nearest(_ fraction: Double) -> String? {
            guard fraction.isFinite, (0...1).contains(fraction) else {return nil}
            let position=fraction*Double(spanGroups)
            // Equal-width windows make this the nearest window in a gap
            // and the selected window everywhere inside a retained region.
            func distance(_ w:Window)->Double {
                abs(Double(w.firstGroup)+Double(FullAnalogRecord.groups)/2-position)
            }
            return records.min {distance($0)<distance($1)}?.section
        }
    }
    let fileSHA256, source: String
    let timebaseVerified=false, relativeDelayVerified=false
    let nominalGroupPS=800
    let groupsPerRecord=FullAnalogRecord.groups
    let waitLimitUS, observedUS: Int?
    let cards:[Card]

    init?(_ item:SD200Recording) {
        var runs=[Card]()
        guard let list=SD200TriggerList(item), let proof=item.provenance else {return nil}
        for name in proof.cards {
            let entries=list.events.filter {$0.card==name}
            guard let base=entries.first, entries.map(\.section)==list.sections,
                  let origin=UInt64(exactly:base.first) else {return nil}
            var windows=[Window]()
            for e in entries {
                guard e.start>=base.start, e.start<1<<61,
                      let leading=UInt64(exactly:e.first),
                      e.before==item.pretriggerGroups, e.holdoff==base.holdoff else {return nil}
                // Subtract native integer counters before scaling. Include
                // the first retained group within the record, which already
                // accounts for the TDC phase and the pre-trigger position.
                let (offset,overflow)=((e.start-base.start)*8).addingReportingOverflow(leading)
                guard !overflow, offset>=origin, let left=Int(exactly:offset-origin),
                      left<=Int.max-FullAnalogRecord.groups, e.before>=0,
                      e.before<FullAnalogRecord.groups else {return nil}
                let gap=windows.last.map {left-$0.endGroupExclusive}
                guard (gap ?? 0)>=0 else {return nil}
                windows.append(Window(section:e.section, firstGroup:left,
                    endGroupExclusive:left+FullAnalogRecord.groups, referenceGroup:left+e.before,
                    gapBeforeGroups:gap, fineNumerator:e.fineNumerator, fineDenominator:e.fineDenominator))
            }
            let saved=windows.count*FullAnalogRecord.groups
            guard let span=windows.last?.endGroupExclusive, span>=saved else {return nil}
            runs.append(Card(card:name,spanGroups:span,savedGroups:saved,
                             unsavedGroups:span-saved,holdoffTicks:base.holdoff,records:windows))
        }
        guard runs.count==(list.paired ? 2:1) else {return nil}
        switch item {
        case .joint(let file,_):
            waitLimitUS=file.checks.input?.deadline.us
            observedUS=file.checks.input?.waitUS
        case .input(let file,_):
            let words=file.source.receipt
            guard words.count>6,let wait=InputWait(marker:words[0]) else {return nil}
            waitLimitUS=wait.deadline.us
            observedUS=Int(words[6]>>32)
        default:
            waitLimitUS=nil
            observedUS=nil
        }
        fileSHA256=list.fileSHA256
        source=list.source
        cards=runs
    }
}
