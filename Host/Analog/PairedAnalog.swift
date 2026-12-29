import Foundation
import CryptoKit

/// Two independent bootstraps from a single disconnected trigger test.
/// Only A has a TDC timestamp. B uses PXI_Trig0. Step tests additionally check B for unwanted response.
struct PairedAnalogSource: Codable {
    var provenance:FullRecordProvenance {FullRecordProvenance(source,[a.table,b.table],bindings)}
    struct Card: Codable {
        let table:CalibrationReport
        let front:AnalogReport
        let trim:TomicTrimReport?
        let words:[UInt64]
    }
    let source:String
    let bindings:[String]?
    let a,b:Card

    static let invalid=ScopeError("Dual-board analog trigger records or handoff timing do not match")
    static let bootWords=Int(PXIeJointWords)
    static let marker=UInt64(0x5160f102)<<32

    var sharedOrigin:InputOrigin? {a.words.first.flatMap(InputOrigin.init(jointWord:))}
    var sharedHoldoff:InputHoldoff? {a.words.first.flatMap(InputHoldoff.init(jointWord:))}
    var fixedInput:Bool {sharedOrigin != nil}
    var stepLayout:JointStepLayout? {a.words.first.flatMap(JointStepLayout.init(word:))}
    var sharedBurst:Bool {stepLayout != nil}
    var pulseClock:Bool {
        sharedBurst && a.words.count==PXIeJointBurstWords && a.words[30]>>32==UInt64(PXIePulseClosed)
    }
    var sharedDeadline:InputDeadline {a.words.first.flatMap(InputOrigin.shared)?.deadline ?? .standard}
    var inputDepth:InputDepth {a.words.first.flatMap(InputOrigin.shared)?.depth ?? .two}
    var slots:Int {stepLayout?.count ?? inputDepth.rawValue}
    var burstTrigger:FullTriggerChoice? {
        guard sharedBurst,a.words.count==wordCount,let key=Int(exactly:a.words[13]),
              let trigger=FullTriggerChoice(key:key),trigger.sharedSteps(version:a.table.version) else {return nil}
        return trigger
    }
    var wordCount:Int {stepLayout?.words ?? inputDepth.jointLayout?.words ?? Self.bootWords}
    var format:String {
        if let steps=stepLayout {return steps.format}
        if fixedInput,let layout=inputDepth.jointLayout {return layout.format}
        return PairedAnalogFile.marker
    }
    var listenerPosition:TomicPosition? {
        guard b.words.count==wordCount,let preset=b.front.preset else {return nil}
        if !fixedInput {return .zero}
        return TomicPosition.listener(b.words[12],preset:preset.field,version:b.table.version)
    }
    struct Check {
        let source:FullAnalogSource?
        let listener:ReferenceBurst?
        let input:InputReport?
        let burstTrigger:FullTriggerChoice?
        var choice:SenseChoice? {
            input?.choice
        }
        var trigger:(input:Int,rising:Bool,levelMV:Double)? {
            if let choice {return (choice.input,choice.rising,choice.levelMV)}
            guard let t=burstTrigger ?? source?.trigger else {return nil}
            return (t.input,t.rising,Double(t.levelMV))
        }
        let recordsA,recordsB:[FullAnalogRecord]
        let deltaTicks:Int64
        var sameSpacing:Bool { spacings.allSatisfy { $0.deltaTicks==0 } }
        struct Spacing:Codable,Equatable {
            let first,last:Int
            let ticksA,ticksB:UInt64
            var deltaTicks:Int64 {Int64(ticksB)-Int64(ticksA)}
        }
        var spacings:[Spacing] {
            guard recordsA.count==recordsB.count else {return []}
            var result=[Spacing]()
            for j in recordsA.indices {
                for i in 0..<j {
                    result.append(Spacing(first:i+1,last:j+1,ticksA:recordsA[j].reference-recordsA[i].reference,
                                          ticksB:recordsB[j].reference-recordsB[i].reference))
                }
            }
            return result
        }
    }

    private func validate(_ c:Card,_ name:String,_ use:CalibrationReport.Use,_ replay:Bool) throws -> TomicProfile {
        let v=c.words,at=sharedOrigin ?? .standard
        guard v.count==wordCount,c.table.version>=106,
              let p=TomicProfile(c.table,card:name,registryID:c.table.registryID,use:use)?.qualified(c.front.preset),
              !p.split || (fixedInput && p.version>=153),
              v[1]>0, "0x"+String(v[1],radix:16)==p.registryID,
              v[2]==(name=="A" ? 2:3),v[3]==wordCount,v[4]==(stepLayout?.depth.span ?? inputDepth.span),
              at.sharedAvailable(p.api),v[5]==at.lead,v[6]==at.trail,
              v[7]==at.before,v[8]==at.after,v[9]==FullAnalogAudit.pages*slots/2,
              v[10]==1,
              c.front.test == .front,(c.table.version>=127 || (c.front.rangeMV==1000 && c.front.bandMHz==20)),
              c.front.verified(against:p),
              c.trim?.verified(against:p) ?? (source=="fixture"), replay || p.api==PXIeStampAPI
        else { throw Self.invalid }
        if let steps=stepLayout {
            guard !fixedInput,p.version>=200,c.trim != nil,
                  JointSeriesPass.front(v,layout:steps,api:p.api),
                  (v[12]==1000 && v[steps.tail+1]>>61<=UInt64(JointSeriesPass.limit)) || burstTrigger?.key==34,
                  v[0]==steps.word(p.api),v[11]==steps.count,v[12]==p.testPresetField,
                  (name=="A" ? burstTrigger != nil:v[13]==0) else {throw Self.invalid}
        } else if fixedInput {
            guard inputDepth.permitsSharedInput(version:p.version),let holdoff=sharedHoldoff,
                  sharedDeadline.sharedAvailable(p.version),holdoff.fits(inputDepth,deadline:sharedDeadline,version:p.version),c.trim != nil,v[11]<=slots,
                  name=="A" ? v[12]==p.testPresetField:listenerPosition != nil,
                  v[0]==at.jointWord(p.api,closed:v[11]==slots,holdoff:holdoff,depth:inputDepth,deadline:sharedDeadline),
                  v[13]<=0x0fffffff,(name=="A")==(v[13]>0),v[14]==0,v[15]==0 else {throw Self.invalid}
        } else {
            guard v[0]==Self.marker|p.api,v[11..<16].allSatisfy({$0==0}) else {throw Self.invalid}
        }
        return p
    }

    // Up to v126 B used its startup path. Never infer an applied profile
    // for these files just because they include the earlier sweep report.
    private func validateListener(_ p:TomicProfile) throws {
        let x=a.words,y=b.words
        let front=stepLayout?.front ?? 80
        if b.table.version<127 {
            guard y[80..<96].allSatisfy({$0==0}) else {throw Self.invalid}
            return
        }
        func lo(_ i:Int) -> Int { Int(y[i]&0xffffffff) }
        func hi(_ i:Int) -> Int { Int(y[i]>>32) }
        let raw:[Int:UInt64]=[50:0x10111f56dc,100:0x10031f56dc,200:0x8091f56dc,500:0x4111f56dc,1000:0x4031f56dc,
                             2000:0x8091f56de,5000:0x4111f56de,10000:0x4031f56de,
                             20000:0x8091fd6dd,50000:0x4111fd6dd]
        let filter:[Int:UInt64]=[20:0x40000000,175:0x80000000,300:0]
        guard hi(front)==0x5160b127,let position=listenerPosition,
              let held=position.localKey(preset:p.testPresetField,version:p.version),lo(front)==held,
              let base=raw[p.testRangeMV],let bits=filter[p.testBandMHz],y[front+15]==base|bits,
              let caps=b.front.compensationCodes,caps.count==2 else {throw Self.invalid}
        let ac=UInt32(position.acMask),term=UInt32(position.loadMask)
        let loads=position.loadCount
        let loaded=p.version>=173 && loads>0
        let entering=loaded ? (0xc03^position.loadMask)<<16:0
        let leaving=loaded ? 0xc03<<16:0
        var commands=12+4*loads,setup=20500+1000*loads,release=10000+1000*loads
        for i in 0...1 {
            let mv=UInt32(p.range(i))
            let dac=i==0 ? lo(front+1):hi(front+1)
            let expected=i==0 ? lo(front+2):hi(front+2)
            let plan=position.plan(p,input:i)
            let atZero=(i==0 ? position.first:position.second)==0
            let allowed=atZero ? 24576...40960:8192...57344
            guard plan.status==PXIeTomicOK,plan.offsetDAC==dac,allowed.contains(dac),
                  let cap=position.compensation(p,input:i),cap.code==expected,
                  position.impedanceOhms[i]==50 || expected==caps[i] else {throw Self.invalid}
            let offset=dac==32768 ? 0:30000,capUS=expected==0 ? 0:10000
            setup+=Int(pxieTomicHeldWait(mv,ac,term,UInt32(i),UInt32(offset+capUS),0))
            release+=Int(pxieTomicHeldWait(mv,ac,term,UInt32(i),UInt32(offset+capUS),1))
            commands+=(offset==0 ? 0:2)+(capUS==0 ? 0:2)
        }
        let proof=Int(pxieTomicSweepProof(UInt32(p.testPresetField),p.api,ac,term))<<16
        guard lo(front+3)==commands,hi(front+3)==2*commands+4+2*loads,lo(front+4)==proof+commands+4+loads,
              (2*commands...(b.table.version>=128 ? min(256*commands,PXIeStreamMaxReads-60):256)).contains(hi(front+4)),
              (setup..<160000).contains(lo(front+5)),(release..<150000).contains(hi(front+5)),
              lo(front+6)==setup+release,hi(front+6)==3,
              [0,2].contains(lo(49)),lo(49)==lo(50),
              lo(front+7)==(lo(49)|entering),hi(front+7)==(lo(50)|leaving),
              (1...2250).contains(lo(front+14)),(1...2250).contains(hi(front+14)) else {throw Self.invalid}
        guard y[front+8]>0,y[front+8]<=y[front+9],y[front+9]<=x[17],x[17]<=y[front+10],y[front+10]<=y[24],
              y[28]<=y[front+11],y[front+11]<=x[22],x[25]<=y[front+12],y[front+12]<=y[front+13],
              (UInt64(lo(front+5))..<180000).contains(y[front+9]-y[front+8]),y[front+10]-y[front+9]<450000,
              y[front+12]>=y[front+11],y[front+12]-y[front+11]<450000,
              (UInt64(hi(front+5))..<160000).contains(y[front+13]-y[front+12]) else {throw Self.invalid}
    }

    func check(replay:Bool=false,allowExpiry:Bool=false) throws -> Check {
        if source=="directDMA" {
            guard let bindings,bindings.count==2,Set(bindings).count==2,
                  bindings.allSatisfy({ key in
                      guard let n=UInt64(key.dropFirst(2),radix:16) else { return false }
                      return n>0 && key=="0x"+String(n,radix:16)
                  }) else { throw Self.invalid }
        } else if source != "fixture" || bindings != nil { throw Self.invalid }
        let use:CalibrationReport.Use=replay ? .fastArchive(fixture:source=="fixture"):.live
        let left=try validate(a,"A",use,replay),right=try validate(b,"B",use,replay)
        let x=a.words,y=b.words
        guard x[1] != y[1],left.api==right.api,sharedBurst || x[93..<96].allSatisfy({$0==0}) else { throw Self.invalid }
        try validateListener(right)
        if sharedBurst {
            guard !allowExpiry else {throw Self.invalid}
            return try burstCheck(left,right)
        }
        if fixedInput {
            guard x[11]==y[11],allowExpiry || x[11]==slots else {throw Self.invalid}
            return try fixedCheck(left,right,replay)
        }
        guard !allowExpiry else {throw Self.invalid}

        let edge=try AnalogReport(test:.edge,profile:left,meta:Array(x[32..<48]),
                                  words:Array(x[48..<93]),replayPaired:replay)
        let origin=FullAnalogSource(source:source,table:a.table,front:a.front,edge:edge,
                events:Array(x[96...]),bindings:bindings,trim:a.trim,round:FullRound(words:Array(x[10..<13])))
        // Through v119 only the fixed A0 rising reference was routable.
        guard let trigger=edge.fullChoice, a.table.version>=120 || trigger.key==33 else { throw Self.invalid }
        let records=try origin.records(replay:replay)
        let (listener,data,received)=try Self.checkReceiver(y,id:right.registryID)
        guard records.count==2 else { throw Self.invalid }
        let spacing=records[1].reference-records[0].reference
        let second=received[1].reference-received[0].reference
        let delta=Int64(second)-Int64(spacing)
        guard delta.magnitude<=1, CrossTiming.fits(listener,second) else { throw Self.invalid }
        try validateOrder(listener,data,masterUS:Int(x[99]>>32))
        return Check(source:origin,listener:listener,input:nil,burstTrigger:nil,recordsA:records,recordsB:received,deltaTicks:delta)
    }

    /// Validate B after its DMA link closes and before acknowledging A.
    static func checkReceiver(_ y:[UInt64],id:String) throws -> (ReferenceBurst,DMAEvents,[FullAnalogRecord]) {
        guard y.count==bootWords,y[2]==3,y[3]==bootWords,
              "0x"+String(y[1],radix:16)==id else { throw invalid }
        let listener=try ReferenceBurst(card:"B",id:id,path:Array(y[16..<32]),
                 control:Array(y[32..<48]),trace:Array(y[48..<64]),times:Array(y[64..<80]),eventDMA:true)
        let data=try DMAEvents(card:"B",id:id,link:Array(y[96..<112]),
                            details:Array(y[112..<128]),trace:Array(y[128...]),routed:true)
        guard listener.verified,!listener.source,listener.busMasterRequested,listener.layout == .fullRate,
              data.verified,data.deferred==true,data.statusAtCompletion==0xc03,
              data.changedWords==8,data.observedBytes==64,data.tagMask==0x9c,
              data.segments.count==2 else { throw Self.invalid }
        var received=[FullAnalogRecord]()
        for i in 0..<2 {
            received.append(try FullAnalogRecord(receiver:data.segments[i],after:received.last?.reference,
                                                 cursor:listener.path[14+i]&0xffffffff))
        }
        return (listener,data,received)
    }

    private func validateOrder(_ b:ReferenceBurst,_ dma:DMAEvents,masterUS:Int) throws {
        let x=a.words,t=b.times,s=b.path
        // Every comparison is on a monotone host clock. Neither card's
        // absolute sample counter is ever subtracted from the other's.
        guard x[16]>0, x[16]>=x[141], x[16]<=x[17], x[17]<=x[18], x[18]-x[17]<32000,
              x[18]<=x[19], x[19]<x[20], x[20]<=x[21], x[21]<=x[22], x[22]-x[21]<32000,
              x[22]<=x[23], x[23]-x[16]<350000, x[23]<=x[24], x[24]<=x[142], x[142]<=x[25],
              x[25]-x[24]>=masterUS, x[25]-x[24]<50000, (1...160).contains(x[26]),(1...160).contains(x[27]),
              x[28]==0 || x[28]==0x2322, x[29]==0, x[30]==0x640148, x[31]==1 else {throw Self.invalid}
        // B has reached the first armed visit before A can drive. The
        // second visit must end before disable. B's DMA starts only once
        // A has released the line; A then waits for B's full completion.
        guard s[8]>=x[17], t[0]<=x[18], x[19]<=t[2], t[7]<=x[20],
              t[13]>=t[7],t[14]>=x[21],t[14]<=t[11],t[15]>0,
              s[12]<=x[22], t[12]<=s[12],t[11]<=t[12],
              t[12]-t[11]>=dma.dma.busMasterWindowUS,
              dma.hostWindowUS[0]>=s[8],dma.hostWindowUS[0]<=t[0],
              dma.hostWindowUS[1]>=t[11],dma.hostWindowUS[1]<=t[12] else { throw Self.invalid }
    }
}

/// A single file publishes both cards, with per-page evidence and no
/// independent A or B file that could be mistaken for a stand-alone run.
struct PairedAnalogFile {
    static let marker="SD200J01",fixedMarker="SD200J02",burstMarker="SD200J03",fourMarker="SD200J04"
    static let headerSize=131072
    static let cardSize=FullAnalogAudit.pages*FullAnalogAudit.size
    static let size=headerSize+2*cardSize
    static let burstSize=headerSize+4*cardSize
    static let formats=[marker,fixedMarker,burstMarker,fourMarker,"SD200J05","SD200J06","SD200J07","SD200J08"]
    static let invalid=PairedAnalogSource.invalid

    struct Header:Codable {
        let source:PairedAnalogSource
        let summaries:[FullAnalogAudit.Summary]

        func bytes() throws -> Data {
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
            let body=try encoder.encode(self)
            guard summaries.count==2,body.count<=headerSize-48 else { throw invalid }
            var data=Data(source.format.utf8)
            var count=UInt64(body.count).littleEndian
            withUnsafeBytes(of:&count) { data.append(contentsOf:$0) }
            data.append(contentsOf:SHA256.hash(data:body))
            data.append(body)
            data.append(Data(count:headerSize-data.count))
            return data
        }

        static func decode(_ raw:Data) throws -> Self {
            guard raw.startIndex==0,raw.count==headerSize,
                  formats.contains(where: { raw.prefix(8)==Data($0.utf8) })
            else { throw invalid }
            let count=FullAnalogAudit.words(raw,8,1)[0]
            guard count>0,count<=headerSize-48 else { throw invalid }
            let json=raw.subdata(in:48..<(48+Int(count)))
            guard Data(SHA256.hash(data:json))==raw[16..<48] else { throw invalid }
            let h=try JSONDecoder().decode(Self.self,from:json)
            guard try h.bytes()==raw else { throw invalid }
            return h
        }
    }

    let url:URL
    let header:Header
    let checks:PairedAnalogSource.Check
    let edges:[FullEdgeReadout?]
    var format:String {header.source.format}
    var pairedLevels:[CenteredLevels]? {
        guard header.source.fixedInput,let senderLevels,let listenerLevels else {return nil}
        return [senderLevels,listenerLevels]
    }
    let senderLevels:CenteredLevels?
    let listenerLevels:CenteredLevels?
    private let sections:[Data]
    private let digest:Data
    private let opened:FullRecordInput.Identity
    var fileIdentity:FullRecordInput.Identity {opened}
    func hasIdentity(_ candidate:FullRecordInput.Identity) -> Bool { opened==candidate }
    var fileSHA256:String { digest.map { String(format:"%02x",$0) }.joined() }

    static func audit(_ src:PairedAnalogSource,_ result:PairedAnalogSource.Check,
                              _ index:Int) throws -> FullAnalogAudit {
        let endpoint=index==0 ? src.a:src.b
        if let choice=result.choice,let holdoff=result.input?.holdoff {
            return try FullAnalogAudit(shared:endpoint.words[1],sender:index==0,
                      api:endpoint.words[0]&0xffffffff,choice:choice,holdoff:holdoff,deadline:result.input?.deadline ?? .standard,records:index==0 ? result.recordsA:result.recordsB)
        }
        if src.sharedBurst {
            return try FullAnalogAudit(paired:endpoint.words[1],sender:index==0,
                                       trigger:index==0 ? result.burstTrigger:nil,
                                       api:endpoint.words[0]&0xffffffff,records:index==0 ? result.recordsA:result.recordsB,pulse:src.pulseClock)
        }
        guard let source=result.source else {throw invalid}
        return try FullAnalogAudit(paired:endpoint.words[1],sender:index==0,
                     trigger:index==0 ? source.trigger:nil,
                     api:endpoint.words[0]&0xffffffff,records:index==0 ? result.recordsA:result.recordsB)
    }

    static func open(_ url:URL) throws -> Self {
        let file=try FullRecordInput(url)
        guard [2,4,8,16].contains(where:{file.count==headerSize+$0*cardSize}) else { throw invalid }
        let header=try Header.decode(file.read(headerSize))
        let slots=header.source.slots
        guard file.count==headerSize+slots*cardSize else {throw invalid}
        let pair=try header.source.check(replay:true)
        var sections=[Data]()
        for i in 0...1 {
            var audit=try audit(header.source,pair,i)
            let observe=SD200ReadStage.observer
            let card=i==0 ? "A":"B"
            try observe?(.pages(card,0,audit.totalPages))
            for j in 0..<audit.totalPages {
                try autoreleasepool {try audit.accept(file.read(FullAnalogAudit.size))}
                try observe?(.pages(card,j+1,audit.totalPages))
            }
            let (summary,raw)=try audit.result()
            guard header.summaries[i]==summary else { throw invalid }
            sections.append(contentsOf:raw)
        }
        // Before v127 a preflight on B did not establish a persistent
        // receiver setting. Older recordings retain the original raw view.
        let listener=header.source.b
        var estimates:CenteredLevels?
        if listener.table.version>=127 {
            guard let profile=TomicProfile(listener.table,card:"B",registryID:listener.table.registryID,
                       use:.fastArchive(fixture:header.source.source=="fixture"))?.qualified(listener.front.preset)
            else {throw invalid}
            estimates=try CenteredLevels(listener:profile,origin:header.source.source,
                          receipt:listener.words,retained:Array(sections.suffix(slots)),
                          records:pair.recordsB,hashes:header.summaries[1].dataSHA256)
        } else {estimates=nil}
        var sender:CenteredLevels?
        if header.source.fixedInput {
            let capture=try header.source.fixedCapture()
            sender=try CenteredLevels(capture,Array(sections.prefix(slots)),pair.recordsA,header.summaries[0].dataSHA256)
        } else {sender=nil}
        if header.source.provenance.displayOrigin=="simulation" {
            sender?.simulated=true
            estimates?.simulated=true
        }
        return Self(url:url,header:header,checks:pair,
                    edges:sections.prefix(slots).map { data in
                        if header.source.sharedBurst {
                            let left=header.source.a
                            return pair.burstTrigger.flatMap { FullEdgeReadout(data,table:left.table,front:left.front,trigger:$0) }
                        }
                        return pair.source.flatMap { FullEdgeReadout(data,source:$0) }
                    },
                    senderLevels:sender,
                    listenerLevels:estimates,sections:sections,digest:try file.finish(),opened:file.identity)
    }

    /// Each reader must finish, close its DMA link and commit its own
    /// complete sequence. No destination is visible until both succeed.
    static func write(to url:URL,source:PairedAnalogSource,
                      read:(Int,Int) throws -> Data,
                      commit:(Int) throws -> Void) throws -> [FullAnalogAudit.Summary] {
        let fm=FileManager.default
        guard url.isFileURL,!fm.fileExists(atPath:url.path) else { throw invalid }
        let pair=try source.check()
        let tmp=url.deletingLastPathComponent().appendingPathComponent(".sd200-pair-"+UUID().uuidString)
        let fd=tmp.withUnsafeFileSystemRepresentation { p -> Int32 in
            guard let p else { return -1 }
            return Darwin.open(p,O_RDWR|O_CREAT|O_EXCL|O_NOFOLLOW|O_CLOEXEC,0o600)
        }
        guard fd>=0 else { throw invalid }
        let file=FileHandle(fileDescriptor:fd,closeOnDealloc:true)
        defer { try? file.close(); try? fm.removeItem(at:tmp) }
        try file.seek(toOffset:UInt64(headerSize))
        var reports=[FullAnalogAudit.Summary]()
        for i in 0...1 {
            var audit=try audit(source,pair,i)
            for seq in 1...audit.totalPages {
                try autoreleasepool {
                    let page=try read(i,seq)
                    try audit.accept(page)
                    try file.write(contentsOf:page)
                }
            }
            reports.append(try audit.result().0)
            guard try file.offset()==headerSize+(i+1)*cardSize*(source.slots/2) else { throw invalid }
            if i==0 { try commit(i) }
        }
        try file.seek(toOffset:0)
        try file.write(contentsOf:Header(source:source,summaries:reports).bytes())
        try file.synchronize()
        try commit(1)
        try fm.linkItem(at:tmp,to:url)
        return reports
    }

    private func check() throws -> FullRecordInput.Identity {
        let file=try FullRecordInput(url)
        guard file.count==Self.headerSize+header.source.slots*Self.cardSize else {throw Self.invalid}
        try file.hashRemaining()
        guard try file.finish()==digest else {throw Self.invalid}
        return file.identity
    }

    /// A non-escaping reader for a single export or analysis operation.
    /// Revalidate the complete file before publishing any successful result.
    func withVerifiedPages<Result>(_ body:(_ read:(Int,Int)throws->FullAnalogFile.Page)throws->Result) throws ->Result {
        let before=try check()
        let value=try body {number,slot in try samples(number,slot:slot,stepView:false)}
        guard try check()==before else {throw Self.invalid}
        return value
    }

    func displayPage(_ number:Int,slot:Int,stepView:Bool=false) throws -> FullAnalogFile.Page {
        try FullRecordInput.display(url,identity:opened) {
            try samples(number,slot:slot,stepView:stepView)
        }
    }

    func page(_ number:Int,slot:Int,stepView:Bool=false) throws -> FullAnalogFile.Page {
        guard (1...FullAnalogFile.pages).contains(number),(0..<header.source.slots).contains(slot) else {throw Self.invalid}
        _=try check()
        return try samples(number,slot:slot,stepView:stepView)
    }

    private func samples(_ number:Int,slot:Int,stepView:Bool) throws -> FullAnalogFile.Page {
        guard (1...FullAnalogFile.pages).contains(number),(0..<header.source.slots).contains(slot) else {throw Self.invalid}
        let span=FullEdgeReadout.stepWindow
        guard !stepView || (number==FullAnalogFile.referencePage && edges.indices.contains(slot) && edges[slot] != nil &&
                            span.lowerBound>=0 && span.upperBound<=FullAnalogRecord.groups) else { throw Self.invalid }
        let offset=stepView ? span.lowerBound:(number-1)*FullAnalogFile.pageSize
        let n=stepView ? span.count:min(FullAnalogFile.pageSize,FullAnalogRecord.groups-offset)
        var columns=[[Int16]](repeating:[],count:8)
        for i in columns.indices { columns[i].reserveCapacity(n) }
        for card in 0...1 {
            sections[header.source.slots*card+slot].withUnsafeBytes { (buf:UnsafeRawBufferPointer) in
                for j in 0..<(4*n) {
                    let word=buf.loadUnaligned(fromByteOffset:offset*8+2*j,as:Int16.self)
                    columns[card*4+(j&3)].append(Int16(littleEndian:word)>>6)
                }
            }
        }
        return .init(first:offset,columns:columns)
    }
}

/// A failed post-exchange inspection is never a successful capture, even if
/// both registry summaries report idle hardware. Keep the two unmodified
/// bootstraps only after both DriverKit workers have returned. The wrapper
/// cannot be decoded as a PairedAnalogSource or mistaken for a waveform.
enum JointInspection {
    enum Stage:String,Codable,CaseIterable {
        case release,decode,request,counters,unmap,expiry,save,reopen,pages,commit
    }
    struct Rejection:Codable {
        let format:String
        let accepted:Bool
        let stage:Stage
        let choice,listener,origin,holdoff:Int
        let deadlineUS:Int?
        let evidence:PairedAnalogSource
    }
    static let filename="AB-rejected.json"
    static let format="SD200JointRejection1"

    static func inspect<T>(in folder:URL,source:PairedAnalogSource,choice:SenseChoice?,
                           listener:Int,origin:InputOrigin,holdoff:InputHoldoff,deadline:InputDeadline = .standard,
                           expectedSteps:FullTriggerChoice?=nil,
                           body:(inout Stage)throws->T) throws -> T {
        var stage=Stage.release
        do {return try body(&stage)}
        catch {
            guard choice != nil || expectedSteps != nil || source.sharedBurst else {throw error}
            let proof=Rejection(format:format,accepted:false,stage:stage,choice:choice?.key ?? expectedSteps?.key ?? source.burstTrigger?.key ?? 0,
                                listener:listener,origin:origin.rawValue,holdoff:holdoff.rawValue,
                                deadlineUS:deadline == .standard ? nil:deadline.us,evidence:source)
            let url=folder.appendingPathComponent(filename)
            let encoder=JSONEncoder()
            encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
            let saved:Bool
            do {
                let data=try encoder.encode(proof)
                guard data.count<=1_048_576,folder.isFileURL else {throw PairedAnalogSource.invalid}
                try data.write(to:url,options:.withoutOverwriting)
                saved=true
            } catch {saved=false}
            let result=saved ? "Rejection diagnostics saved to "+filename:"Rejection diagnostics were not written"
            throw ScopeError("\(error.localizedDescription) (\(stage.rawValue), \(result))")
        }
    }
}

/// One explicitly requested four-record group on the two original services.
/// Pass zero is the historical single-shot protocol. The final header
/// word holds the pass ticket. Starting with v276, a prior reference also
/// selects the post-readout hardware checks and the initial record count.
struct JointSeriesPass:Equatable,Sendable {
    static let limit=Int(PXIeJointSeriesLimit)
    static let clockLimit=Int(PXIeClockSeriesLimit)
    static func extended(_ p:[String:Int]) -> Bool {
        p["ProbeVersion",default:0]>=Int(PXIeApertureAPI)-0x51600000+5 &&
        p["OscStep"]==4 && p["OscReady"]==1 && p["OscRestored"]==1 && p["OscFailure"]==0
    }
    static let mask=(UInt64(1)<<61)-1
    static let firstVersion=Int(PXIeJointSeriesAPI)-0x51600000+5
    let number:Int
    let previous,first,last:UInt64
    var ticket:UInt64 {UInt64(number)<<61 | previous}

    static func token(_ base:UInt64,pass:Int,clock:Bool=false,pulse:Bool=false) throws -> UInt64 {
        guard (1...(clock ? clockLimit:limit)).contains(pass),base<=65535,
              !pulse || base==0x2202 || base==3 else {throw PairedAnalogSource.invalid}
        return (UInt64(pulse ? PXIePulseSeriesTag:PXIeJointSeriesTag)+UInt64(pass))<<32 | base
    }
    static func valid(_ ticket:UInt64,api:UInt64,count:Int) -> Bool {
        let n=Int(ticket>>61)
        return ticket==0 || (api>=UInt64(PXIeJointSeriesAPI) && api<=UInt64(PXIeStampAPI) &&
            count==4 && (1...(api>=UInt64(PXIeApertureAPI) ? clockLimit:limit)).contains(n) && (n==1)==(ticket&mask==0))
    }
    static func front(_ words:[UInt64],layout:JointStepLayout,api:UInt64) -> Bool {
        guard words.count==layout.words else {return false}
        if words[12]==1000 {return true}
        let ticket=words[layout.tail+1]
        return words[12]==PXIeWidePilotFront && api>=UInt64(PXIeWidePilotAPI) &&
            ticket != 0 && valid(ticket,api:api,count:layout.count)
    }
    static func rearm(_ ticket:UInt64,api:UInt64,count:Int) throws -> UInt64 {
        guard valid(ticket,api:api,count:count) else {throw PairedAnalogSource.invalid}
        return api>=UInt64(PXIeJointRearmAPI) ? ticket&mask:0
    }
    init?(ticket:UInt64,records:[FullAnalogRecord],api:UInt64) {
        guard ticket != 0,Self.valid(ticket,api:api,count:records.count),
              let a=records.first,let b=records.last,a.reference<b.reference,b.reference<=Self.mask,
              ticket&Self.mask==0 || (ticket&Self.mask<a.start &&
              (api<UInt64(PXIeJointRearmAPI) || a.start-(ticket&Self.mask)>=UInt64(PXIeCrossPostTicks))) else {return nil}
        number=Int(ticket>>61)
        previous=ticket&Self.mask
        first=a.reference
        last=b.reference
    }
    init?(_ p:[String:Int]) {
        guard let v=p["ProbeVersion"],v>=Self.firstVersion,v<=TomicFrontPreset.current,
              let n=p["JointPass"],(1...(Self.extended(p) ? Self.clockLimit:Self.limit)).contains(n),
              let prior=p["JointPrevious"],prior>=0,(n==1)==(prior==0),
              let a=p["JointFirst"],a>prior,let b=p["JointLast"],b>a,UInt64(b)<=Self.mask
        else {return nil}
        number=n;previous=UInt64(prior);first=UInt64(a);last=UInt64(b)
    }
    func fields(archived:Bool)->[String:Int] {
        ["JointPass":number,"JointPrevious":Int(previous),"JointFirst":Int(first),
         "JointLast":Int(last),"JointArchived":archived ? 1:0]
    }
    func ack(id:UInt64,transfers:Int) -> [UInt64] {
        [UInt64(PXIeStampAPI),id,ticket,first,last,UInt64(transfers),UInt64(number),1]+Array(repeating:0,count:8)
    }
    static func paired(_ values:[Self]) -> Bool {
        guard values.count==2,values[0].number==values[1].number else {return false}
        let a=values[0].last-values[0].first,b=values[1].last-values[1].first
        return max(a,b)-min(a,b)<=1
    }
    static func metadata(_ source:PairedAnalogSource,_ check:PairedAnalogSource.Check) throws -> [Self] {
        guard let layout=source.stepLayout else {return []}
        let inputs=[source.a,source.b],sets=[check.recordsA,check.recordsB]
        guard inputs.allSatisfy({$0.words.count==layout.words}) else {throw PairedAnalogSource.invalid}
        if inputs.allSatisfy({$0.words.last==0}) {return []}
        let result=inputs.enumerated().compactMap { (i,item) in
            Self(ticket:item.words[layout.tail+1],records:sets[i],api:item.words[0]&0xffff_ffff)
        }
        guard paired(result),result[0].number<=limit || check.burstTrigger?.key==34
        else {throw PairedAnalogSource.invalid}
        return result
    }
    /// Return indices in acquisition order, anchored at the two latest
    /// service receipts. Nil indicates ambiguity. A missing or unrelated
    /// predecessor stops traversal, even if the other board's ticks match.
    static func chain(_ candidates:[[Self]],endingAt latest:[Self]) -> [Int]? {
        if latest.isEmpty {
            guard candidates.count<=1,candidates.allSatisfy({$0.isEmpty}) else {return nil}
            return Array(candidates.indices)
        }
        guard paired(latest),candidates.allSatisfy({paired($0)}) else {return nil}
        var groups=[Int:Int]()
        for (i,item) in candidates.enumerated() {
            guard groups.updateValue(i,forKey:item[0].number)==nil else {return nil}
        }
        guard var current=candidates.firstIndex(of:latest) else {return []}
        var result=[current]
        while let prior=groups[candidates[current][0].number-1] {
            guard candidates[current].map(\.previous)==candidates[prior].map(\.last) else {break}
            current=prior
            result.append(prior)
        }
        return result.reversed()
    }

    static func confirmed(_ probes:[[String:Int]]) -> [Self]? {
        let result=probes.compactMap(Self.init)
        guard paired(result),probes.allSatisfy({$0["JointArchived"]==1 && $0["JointBurstCount"]==4})
        else {return nil}
        return result
    }
    /// The wide high-impedance path belongs to the clock pilot only.
    /// It is never selected implicitly by the regular four-pass probe run.
    static func clockFront(_ probes:[[String:Int]]) -> TomicFrontPreset? {
        guard probes.count==2,let v=probes[0]["ProbeVersion"],probes[1]["ProbeVersion"]==v,
              let first=TomicFrontPreset(snapshot:probes[0]),!first.split,
              TomicFrontPreset(snapshot:probes[1])==first,
              first.field==1000 || (v>=Int(PXIeWidePilotAPI)-0x51600000+5 &&
                                    first.field==PXIeWidePilotFront) else {return nil}
        return first
    }
    static func next(_ probes:[[String:Int]]) -> Int? {
        guard probes.count==2,probes.allSatisfy({$0["ProbeVersion",default:0]>=firstVersion &&
              $0["Recheck"]==2}) else {return nil}
        if !probes.contains(where:{$0["JointPass"] != nil}) {
            return PairedAnalogTrial.mayArm(probes,burst:true,widePilot:true) ? 1:nil
        }
        let clock=probes.contains(where:{$0["OscStep"] != nil})
        let end=probes.allSatisfy(extended) ? clockLimit:limit
        guard let pair=confirmed(probes),pair[0].number<end,
              PairedAnalogTrial.committed(probes,burst:true) else {return nil}
        if clock && !probes.allSatisfy({row in
            row["OscStep"]==min(limit,pair[0].number) && row["OscReady"]==1 &&
            row["OscRestored"]==1 && row["OscFailure"]==0 && row["JointArchived"]==1 &&
            (pair[0].number>limit || row["OscReference"]==row["JointLast"])
        }) {return nil}
        return pair[0].number+1
    }
    /// Keep the ordinary four-pass and clock-calibration sessions separate
    /// even for direct native CLI calls that skip the desktop workflow.
    static func workflow(_ probes:[[String:Int]],clock:Bool,burst:Bool,depth:InputDepth,
                         pass:Int,trigger:FullTriggerChoice?) -> Bool {
        let marked=probes.contains { p in p.keys.contains(where:{$0.hasPrefix("Osc")}) }
        if !clock {return !marked && (!burst || clockFront(probes)?.field==1000)}
        guard probes.count==2,burst,depth == .four,trigger?.key==34,
              (1...clockLimit).contains(pass),next(probes)==pass,clockFront(probes) != nil,
              probes.allSatisfy({ p in
                  p["ProbeVersion"]==TomicFrontPreset.current && p["PCICommand"]==0
              }) else {return false}
        if pass==1 {return !marked}
        return marked && probes.allSatisfy { p in
            p["OscStep"]==min(pass-1,limit) && p["OscChecks"]==2 &&
            p["OscReady"]==1 && p["OscRestored"]==1 && p["OscFailure"]==0 &&
            p["OscAt"]==0 && p["OscLast"]==0 && (p["OscReference"] ?? 0)>0 &&
            (pass<=5 || (p["OscReference"] ?? 0)<=(p["JointPrevious"] ?? 0))
        }
    }
    static func admits(_ probes:[[String:Int]],burst:Bool,depth:InputDepth,pass:Int) -> Bool {
        if pass==0 {return PairedAnalogTrial.mayArm(probes,burst:burst,stepDepth:depth)}
        return burst && depth == .four && next(probes)==pass
    }
    static func check(_ readings:[Self],pass:Int,prior:[[String:Int]]) throws {
        if pass==0 && readings.isEmpty {return}
        guard paired(readings),readings[0].number==pass,prior.count==2 else {throw PairedAnalogSource.invalid}
        for i in 0...1 {
            guard let expected=UInt64(exactly:prior[i]["JointLast"] ?? 0),readings[i].previous==expected
            else {throw PairedAnalogSource.invalid}
        }
    }
}

enum PairedAnalogTrial {
    static let command="joint-edge-once"
    static let burstCommand="joint-burst-disconnected"
    static let seriesCommand="joint-series-disconnected"
    static func seriesArgument(_ value:String) -> Int? {
        (1...JointSeriesPass.limit).first(where:{value==String($0)})
    }
    static func stepArguments(_ args:[String],version:Int) throws -> (FullTriggerChoice,InputDepth) {
        let (selected,depth)=try BurstReport.arguments(args,version:version)
        let trigger=selected ?? .standard("A")
        guard JointStepLayout(depth,version:version) != nil,trigger.sharedSteps(version:version),
              args.count<4 || version>=264 else {throw PairedAnalogSource.invalid}
        return (trigger,depth)
    }
    static let filename="AB.pxjoint"
    static let inputCommand="joint-input-disconnected",expiration="AB-expired.json"

    struct InputResult:Codable,Equatable {
        let report:InputReport
        let summaries:[FullAnalogAudit.Summary]
    }
    // B gets a distinct, canonical argument block. Its zero setting
    // stays implicit. This prevents A's controls from leaking into B.
    static func inputSettings(_ args:[String],preset:TomicFrontPreset,version:Int=TomicFrontPreset.current)->(SenseChoice,TomicPosition,InputOrigin,InputHoldoff)? {
        guard let first=args.first,let input=Int(first),(0...1).contains(input) else {return nil}
        return inputSettings(args,rangeMV:preset.range(input),preset:preset,version:version)
    }
    static func inputSettings(_ args:[String],rangeMV:Int,preset:TomicFrontPreset?=nil,
                              version:Int=TomicFrontPreset.current)->(SenseChoice,TomicPosition,InputOrigin,InputHoldoff)? {
        let holdoff=InputHoldoff.allCases.first { $0 != .off && $0.suffix.first==args.last } ?? .off
        guard holdoff.sharedAvailable(version) else {return nil}
        let args=args.dropLast(holdoff.suffix.count)
        let origin=InputOrigin.allCases.first { $0 != .standard && $0.suffix.first==args.last } ?? .standard
        guard origin == .standard || (version>=165 && version<=TomicFrontPreset.current) else {return nil}
        let body=args.dropLast(origin.suffix.count)
        let split=body.firstIndex(of:"B") ?? body.count
        let first=Array(body.prefix(split))
        let rest=Array(body.dropFirst(split))
        guard let c=SenseChoice.decode(first,rangeMV:rangeMV,receiver:true,preset:preset,version:version),
              let b=TomicPosition(arguments:Array(rest.dropFirst())),
              b.listenerArguments==rest else {return nil}
        return (c,b,origin,holdoff)
    }
    // Preserve the two-record grammar. Each longer request carries
    // exactly one count, after B's settings and before timing options.
    static func inputPlan(_ args:[String],preset:TomicFrontPreset,version:Int=TomicFrontPreset.current)
        -> (SenseChoice,TomicPosition,InputDepth,InputOrigin,InputHoldoff,InputDeadline)? {
        let deadline=InputDeadline.allCases.first { $0 != .standard && $0.suffix.first==args.last } ?? .standard
        guard deadline.sharedAvailable(version) else {return nil}
        var body=Array(args.dropLast(deadline.suffix.count))
        var depth=InputDepth.two
        if let i=body.firstIndex(where:{["4r","8r","16r"].contains($0)}) {
            guard let requested=InputDepth.allCases.first(where:{$0.suffix==[body[i]]}),
                  requested.permitsSharedInput(version:version) else {return nil}
            body.remove(at:i)
            depth=requested
        }
        guard let (c,b,at,h)=inputSettings(body,preset:preset,version:version),h.fits(depth,deadline:deadline,version:version),
              args==c.arguments+b.listenerArguments+depth.suffix+at.suffix+h.suffix+deadline.suffix else {return nil}
        return (c,b,depth,at,h,deadline)
    }
    static func inputFields(_ index:Int,phase:Int,pages:Int,transfers:Int,preset:Int,
                            choice:SenseChoice,count:Int,polls:Int,origin:InputOrigin,holdoff:InputHoldoff = .off,depth:InputDepth = .two,deadline:InputDeadline = .standard) -> [String:Int] {
        let closed=count==depth.rawValue
        var p=fields(index,phase:phase,pages:pages,transfers:transfers,preset:preset)
        p["JointChoice"]=index==0 ? choice.key:0
        p["JointInput"]=1
        p["JointInputCount"]=count
        if depth.rawValue>=4 {
            p["JointInputTarget"]=depth.rawValue
            p["JointEventBytes"]=(index==0 ? 40:32)*depth.rawValue
        }
        p["JointExpired"]=closed ? 0:1
        p["JointMaster"]=closed ? 1:0
        p["JointInputPolls"]=polls
        if deadline != .standard {p["JointDeadlineUS"]=deadline.us}
        if origin != .standard {p["JointPretrigger"]=origin.before}
        if holdoff != .off {p["JointHoldoffTicks"]=holdoff.ticks}
        p["JointNoCreditReason"]=closed ? 0:28
        if !closed {
            p["JointEventBytes"]=0
            p["JointTags"]=0
            p["JointReady"]=0
        }
        return p
    }
    static func finishedInput(_ probes:[[String:Int]],expected:SenseChoice?=nil,records:Int?=nil,listener:TomicPosition?=nil,origin requested:InputOrigin?=nil,holdoff requestedHoldoff:InputHoldoff?=nil,depth requestedDepth:InputDepth?=nil,deadline requestedDeadline:InputDeadline?=nil) -> Bool {
        guard probes.count==2,let depth=InputDepth(rawValue:probes[0]["JointInputTarget",default:2]),
              depth.permitsSharedInput(version:probes[0]["ProbeVersion",default:0]),requestedDepth==nil || requestedDepth==depth,
              probes.allSatisfy({ [2,3].contains($0["Recheck",default:0]) }) else { return false }
        let before=probes.map { row -> [String:Int] in
            var p=row.filter { !$0.key.hasPrefix("Joint") }
            p["Recheck"]=2
            return p
        }
        let slots=depth.rawValue,factor=depth.rawValue/2
        guard mayArm(before,fixed:true,depth:depth),let key=probes[0]["JointChoice"],
              let preset=TomicFrontPreset(snapshot:before[0]),let v=before[0]["ProbeVersion"],v>=143,
              let choice=SenseChoice(key:key,preset:preset,version:v),
              choice.held.localKey(preset:preset.field,version:v) != nil,
              let origin=InputOrigin.allCases.first(where:{$0.before==probes[0]["JointPretrigger",default:PXIeDepthPre]}),
              origin == .standard || v>=165,requested==nil || origin==requested,
              let holdoff=InputHoldoff.allCases.first(where:{$0.ticks==probes[0]["JointHoldoffTicks",default:0]}),
              let deadline=InputDeadline.allCases.first(where:{$0.us==probes[0]["JointDeadlineUS",default:PXIeInputDefaultUS]}),
              deadline.sharedAvailable(v),requestedDeadline==nil || requestedDeadline==deadline,
              holdoff.sharedAvailable(v),holdoff.fits(depth,deadline:deadline,version:v),requestedHoldoff==nil || holdoff==requestedHoldoff,
              expected==nil || expected==choice,let n=probes[0]["JointInputCount"],(0...slots).contains(n),
              records==nil || records==n else {return false}
        for (i,p) in probes.enumerated() {
            let actual=p.filter { $0.key.hasPrefix("Joint") }
            guard let count=actual["JointTransfers"], n==slots ? (1378*factor...1384*factor).contains(count):count==0,
                  let polls=actual["JointInputPolls"],(1...(i==0 ? 81:220)).contains(polls),
                  let preset=TomicFrontPreset(snapshot:p),
                  let value=actual["JointPreset"],let raw=UInt64(exactly:value),
                  let result=TomicPosition.listener(raw,preset:preset.field,version:v),
                  i==0 ? result == .zero:(listener==nil || listener==result),
                  actual==inputFields(i,phase:4,pages:n==slots ? PXIeFullBatches*factor:0,transfers:count,preset:value,
                                      choice:choice,count:n,polls:polls,origin:origin,holdoff:holdoff,depth:depth,deadline:deadline) else {return false}
        }
        return true
    }

    static func expiry(_ url:URL) throws -> PairedAnalogSource {
        let data=try boundedFile(url,maxMiB:1)
        let source=try JSONDecoder().decode(PairedAnalogSource.self,from:data)
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys,.withoutEscapingSlashes]
        guard source.fixedInput,try encoder.encode(source)==data,
              try source.check(replay:true,allowExpiry:true).input?.expired==true else {throw PairedAnalogSource.invalid}
        return source
    }

    static func commitReceipt(_ last:[UInt64],id:UInt64,fixed:Bool=false,burst:Bool=false,stepDepth:InputDepth = .four,origin:InputOrigin = .standard,holdoff:InputHoldoff = .off,depth:InputDepth = .two,deadline:InputDeadline = .standard,blocks:Bool=false) throws -> [UInt64] {
        let steps=burst ? JointStepLayout(stepDepth):nil
        guard burst ? steps != nil:stepDepth == .four,
              depth == .two || (fixed && depth.permitsSharedInput(version:TomicFrontPreset.current)),
              deadline == .standard || (fixed && deadline.sharedAvailable(TomicFrontPreset.current)),
              holdoff.fits(depth,deadline:deadline),
              !burst || (!fixed && PXIeStampAPI>=0x516000c3),
              holdoff == .off || (fixed && holdoff.sharedAvailable(TomicFrontPreset.current)),
              origin == .standard || (fixed && origin.sharedAvailable(UInt64(PXIeStampAPI))) else {throw PairedAnalogSource.invalid}
        let marker=steps?.word(0) ?? (
            fixed ? origin.jointWord(0,closed:true,holdoff:holdoff,depth:depth,deadline:deadline):PairedAnalogSource.marker)
        let factor=UInt64((steps?.count ?? depth.rawValue)/2)
        let logical=(blocks ? UInt64(2*PXIeSegmentBufferFrames):1378)*factor
        guard last.count==16,last[0]==marker|UInt64(PXIeStampAPI),
              !blocks || (!burst && origin == .standard && holdoff == .off && deadline == .standard),
              id>0,last[1]==id,last[2]==UInt64(PXIeFullBatches)*factor,last[4]==logical,
              (logical...logical+6*factor).contains(last[5]),last[6]==42_238_976*factor,
              last[9]==PXIeFullReceived,last[13]==0,last[14]==0,
              last[15]==(blocks ? UInt64(PXIeJointBlocksTag):0) else {
            throw PairedAnalogSource.invalid
        }
        var committed=last
        committed[9]=UInt64(PXIeFullCommitted)
        return committed
    }

    static func mayArm(_ probes:[[String:Int]],fixed:Bool=false,burst:Bool=false,stepDepth:InputDepth = .four,depth:InputDepth = .two,widePilot:Bool=false) -> Bool {
        guard burst || stepDepth == .four,
              depth == .two || (fixed && !burst && probes.count==2 &&
              probes.allSatisfy({depth.permitsSharedInput(version:$0["ProbeVersion",default:0])})) else {return false}
        if burst {
            guard !fixed,let selected=JointSeriesPass.clockFront(probes),
                  selected.field==1000 || (widePilot && stepDepth == .four),
                  probes.allSatisfy({JointStepLayout(stepDepth,version:$0["ProbeVersion",default:0]) != nil}) else {return false}
        }
        if probes.contains(where:{$0["AnalogSweep"] != nil}) {
            return fixed && probes.allSatisfy({$0["ProbeVersion",default:0]>=153}) && InputReport.next(probes)=="A"
        }
        guard probes.count==2, TomicTrimReport.count(probes)==2,
              FullAnalogTrial.nextRound(probes,card:"A")==1 else { return false }
        return probes.allSatisfy { p in
            p["ProbeVersion"]==Int(PXIeStampAPI)-0x51600000+5 && TomicFrontPreset(snapshot:p) != nil &&
            !p.keys.contains(where:{ $0.hasPrefix("Joint") }) &&
            p["PatternMatched"]==1 && p["PatternCount"]==96 && p["PatternRestored"]==1 &&
            p["PatternFailure"]==0
        }
    }

    static func fields(_ index:Int,phase:Int,pages:Int,transfers:Int,preset:Int,trigger:FullTriggerChoice = .standard("A"),burst:Bool=false,stepDepth:InputDepth = .four) -> [String:Int] {
        let a=index==0
        var result=["JointPreset":preset,"JointChoice":a ? trigger.key:0,"JointPhase":phase,"JointSource":a ? 1:0,"JointStage":a ? 10:9,
                "JointFailure":0,"JointControl":0,"JointReadFailure":0,"JointEventFailure":0,
                "JointEventBytes":a ? 80:64,"JointTags":a ? 0xbc:0x9c,
                "JointRestored":1,"JointRetained":0,"JointPages":pages,
                "JointFrames":pages*13,"JointTransfers":transfers,"JointReady":phase==4 ? 1:0]
        if burst {
            result["JointBurstCount"]=stepDepth.rawValue
            result["JointEventBytes"]=stepDepth.rawValue*(a ? 40:32)
        }
        return result
    }

    static func committed(_ probes:[[String:Int]],expected:FullTriggerChoice?=nil,burst:Bool=false,stepDepth:InputDepth = .four) -> Bool {
        guard probes.count==2, probes.allSatisfy({ [2,3].contains($0["Recheck",default:0]) }) else { return false }
        let before=probes.map { row -> [String:Int] in
            var p=row.filter { !$0.key.hasPrefix("Joint") }
            p["Recheck"]=2
            return p
        }
        let series=JointSeriesPass.confirmed(probes)
        if series != nil && (!burst || stepDepth != .four) {return false}
        let factor=burst ? stepDepth.rawValue/2:1
        guard let key=probes[0]["JointChoice"],
              mayArm(before,burst:burst,stepDepth:stepDepth,widePilot:series != nil && key==34),
              let trigger=FullTriggerChoice(key:key),
              !burst || trigger.sharedSteps(version:probes[0]["ProbeVersion",default:0]),
              let span=before[0]["AnalogRangeMV"],trigger.allowed(rangeMV:span),
              expected==nil || expected==trigger else { return false }
        for (i,p) in probes.enumerated() {
            let actual=p.filter { $0.key.hasPrefix("Joint") }
            guard let n=actual["JointTransfers"], (1378*factor...1384*factor).contains(n),
                  let preset=TomicFrontPreset(snapshot:p) else {return false}
            var expected=fields(i,phase:4,pages:PXIeFullBatches*factor,transfers:n,preset:preset.field,trigger:trigger,burst:burst,stepDepth:stepDepth)
            if let series {expected.merge(series[i].fields(archived:true)) {_,v in v}}
            guard actual==expected else {return false}
        }
        return true
    }
}

// The listener may cross its second waiting state between two polls.
// Accept two independent event records only after both count latches,
// channel isolation and the closed timestamp DMA link have been checked.
extension PairedAnalogSource {
    static func fixedReceiver(_ y:[UInt64],id:String,api:UInt64,preset:Int,preview:Bool,origin:InputOrigin = .standard,holdoff:InputHoldoff = .off,depth:InputDepth = .two,deadline:InputDeadline = .standard) throws -> [FullAnalogRecord] {
        let slots=depth.rawValue
        let extra=128+depth.eventCapacity+5
        let padding=extra+2*slots-4
        guard (0x5160008a...UInt64(PXIeStampAPI)).contains(api),
              let length=depth.jointLayout?.words,depth.permitsSharedInput(version:Int(api)-0x51600000+5),
              padding<=length,deadline.sharedAvailable(Int(api)-0x51600000+5),
              holdoff.fits(depth,deadline:deadline,version:Int(api)-0x51600000+5),
              y.count==length,origin.sharedAvailable(api),
              y[1]>0,"0x"+String(y[1],radix:16)==id,
              Array(y[2...10])==[3,UInt64(length),UInt64(depth.span),UInt64(origin.lead),
                  UInt64(origin.trail),UInt64(origin.before),UInt64(origin.after),UInt64(PXIeFullBatches*slots/2),1],
              y[11]<=slots,y[12]==preset,y[13...15].allSatisfy({$0==0}),
              TomicPosition.listener(y[12],preset:preset&65535,version:Int(api)-0x51600000+5) != nil,
              !preview || y[80..<96].allSatisfy({$0==0}) else {throw invalid}
        let closed=y[11]==slots
        let load=api>=0x516000a8 ? preset>>26:0
        let expectedStatus=0xc03^load
        func lo(_ i:Int)->Int {Int(y[i]&0xffff_ffff)}
        func hi(_ i:Int)->Int {Int(y[i]>>32)}
        let before=hi(17),active=lo(19),after=hi(20)
        func status(_ v:Int)->Bool {before==2 && [0x3c077,0x3c076].contains(v)}
        let matches=(active==0x10108 || (active==before && before != 0x4000)) && [0,0x6000f].contains(hi(19))
        guard holdoff.sharedAvailable(Int(api)-0x51600000+5),y[0]==origin.jointWord(api,closed:closed,holdoff:holdoff,depth:depth,deadline:deadline),
              lo(16)==9,hi(16)==1,lo(17)==0,[0,2,0x4000].contains(before),y[18]==0,
              matches || (status(active) && hi(19)==0),lo(20)==0,
              after==before || after==0x4000 || status(after),
              y[21]==0xffff_ffff_0000_0000,y[22]==0,lo(23)==6,hi(23)==(closed ? 3:1),
              y[26]==0,y[27]==0,y[29]==0,y[30]==UInt64.max,y[31]==UInt64.max else {throw invalid}
        let polls=lo(39),idle=lo(52),serial=hi(52),config=lo(53)
        guard y[24]>0,y[24]<=y[25],y[25]<=y[64],y[64]<y[66],y[66]<=y[67],
              y[67]<=y[77],y[77]<=y[78],y[78]<=y[28],y[28]-y[24]==y[35],y[35]<350000,
              y[66]-y[25]<deadline.listenerLimit,y[78]-y[77]<32000,(1...160).contains(y[79]),
              y[65]>=64,y[65]%8==0,y[65]<PXIeCrossStride-PXIeStreamGuard,
              (1...220).contains(polls),lo(68)>0,lo(68)<=polls,hi(68)==polls,
              (3...384).contains(idle),serial>=4,config>=4,hi(53)&3==2,
              lo(34)==102+polls+idle+serial+config,lo(34)<=PXIeStreamMaxReads,
              hi(34)==(closed ? 51:52)+2*(polls+idle),hi(34)<=PXIeStreamMaxWrites else {throw invalid}
        guard y[32]==10<<32,lo(33)==(closed ? 0x7fff:0x7d7f),hi(33)==1,y[36]==0,lo(37)==1,
              hi(38)==1,y[41]==y[11],y[43]==y[11],hi(44)==1,y[45]==0xd3,
              y[46]==0xffff_0000_ffff,lo(47) & ~0x40000==0x402,hi(47) & ~0x40000==0x402,
              lo(48)==hi(48),[0,4].contains(lo(48)),[0,2].contains(lo(49)),hi(49)==16,
              lo(49)==lo(50),[0xd3,0x13].contains(hi(50)),lo(51)==0x8e0,hi(51)==0x80000440,
              lo(54)==PXIeRecordPoints,hi(54)==depth.span,y[55]==1,y[56]==0xf004,
              (1...UInt64(4*slots)).contains(y[57]),y[padding...].allSatisfy({$0==0}) else {throw invalid}
        if !closed && api>=0x516000af {
            guard y[67]<=y[62],y[62]<=y[63],y[63]<=y[77] else {throw invalid}
        } else {
            guard y[62]==0,y[63]==0 else {throw invalid}
        }
        var last=0,previous=0,mask=0,firstWait=0
        for i in 0..<(4*slots) {
            let k=i<8 ? 58+i/2:extra+(i-8)/2
            let code=i%2==0 ? lo(k):hi(k)
            if i>=y[57] {
                guard code==0 else {throw invalid}
                continue
            }
            let state=code&255,at=code>>8
            guard [3,5,6,10].contains(state),state != last,last != 10,
                  at>previous,at<=polls,i != 0 || (state==hi(37) && at==1),
                  firstWait>0 || state==3 || state==5 else {throw invalid}
            if state==5 && firstWait==0 {firstWait=at}
            mask|=1<<state
            last=state
            previous=at
        }
        guard firstWait==lo(68),last==lo(38),mask==hi(39),hi(69)==(closed ? 4:3),
              (1...512).contains(lo(71)),hi(71) & ~0x40000==0x402,lo(72)<=40,lo(72)%8==0,hi(72)==2,
              y[73]==pxieTomicListenerWord(y[12],api,0),y[74]==pxieTomicListenerWord(y[12],api,1)
        else {throw invalid}
        guard load==0 || (lo(44)==expectedStatus && lo(69)==expectedStatus) else {throw invalid}
        if !closed {
            guard y[75]==0,y[76]==0,mask & ~0x68==0,
                  (1...65535).contains(lo(44)),lo(44)&0x100==0,
                  (1...65535).contains(lo(69)),lo(69)&0x100==0,
                  lo(70)==0x281,hi(70)==0xc0,
                  (64..<UInt64(deadline.cursorBound)).contains(y[40]),y[40]%8==0,
                  y[42]==0 || (y[42]>=y[40] && y[42]<deadline.cursorBound && y[42]%8==0),
                  y[96..<extra].allSatisfy({$0==0}) else { throw invalid }
            return []
        }
        let d=try DMAEvents(card:"B",id:id,link:Array(y[96..<112]),
                           details:Array(y[112..<128]),trace:Array(y[128..<extra]),routed:true,loadMask:load,depth:depth)
        guard last==10,previous==polls,y[40]==0,y[42]==0,lo(44)==expectedStatus,lo(69)==expectedStatus,
              lo(70)==d.flags,hi(70)==lo(96+PXIeLinkFlags),
              lo(71)==d.resetPolls,hi(71)==d.streamState[3],lo(72)==d.preArmCount,
              y[78]<=y[75],y[75]<=y[76],y[76]<=y[28],
              y[76]-y[75]>=d.dma.busMasterWindowUS,y[76]-y[75]<50000,
              d.verified,d.deferred==true,d.statusAtCompletion==expectedStatus,
              d.changedWords==4*slots,d.observedBytes==32*slots,d.tagMask==0x9c,d.segments.count==slots,
              d.hostWindowUS.count==2,d.hostWindowUS[0]>=y[24],d.hostWindowUS[0]<=y[64],
              d.hostWindowUS[1]>=y[75],d.hostWindowUS[1]<=y[76] else {throw invalid}
        var records=[FullAnalogRecord]()
        for (i,segment) in d.segments.enumerated() {
            let r=try FullAnalogRecord(receiver:segment,after:records.last?.reference,
                         cursor:i==0 ? y[65]:nil,origin:origin,depth:depth,ordinal:i+1,sharedInput:slots>=4 || deadline != .standard,deadline:deadline)
            if let previous=records.last,!holdoff.acceptsReceiver(previous.reference,r.reference) {throw invalid}
            records.append(r)
        }
        guard records[slots-1].reference-records[0].start+UInt64(origin.trail)<=(y[67]-y[25])*(slots==16 || deadline != .standard ? 157:200)+512 else {throw invalid}
        return records
    }

    func fixedCapture() throws -> any CenteredCapture {
        let x=a.words
        guard x.count==wordCount,let origin=sharedOrigin,let holdoff=sharedHoldoff,
              x[0]==origin.jointWord(x[0]&0xffff_ffff,closed:true,holdoff:holdoff,depth:inputDepth,deadline:sharedDeadline),
              x[11]==slots,let trim=a.trim else {throw Self.invalid}
        let receipt=Array(x[32..<48])+Array(x[96..<(80+inputDepth.receiptWords)])
        if source=="fixture" && bindings==nil {
            return PassiveSource(source:source,table:a.table,front:a.front,receipt:receipt)
        }
        guard source=="directDMA",let bindings else {throw Self.invalid}
        return InputSource(source:source,table:a.table,front:a.front,trim:trim,bindings:bindings,receipt:receipt)
    }

    private func fixedCheck(_ p:TomicProfile,_ q:TomicProfile,_ replay:Bool) throws -> Check {
        let x=a.words,y=b.words
        let closed=x[11]==slots
        guard let origin=sharedOrigin,let holdoff=sharedHoldoff,let preset=listenerPosition?.listenerKey(preset:q.testPresetField,version:q.version) else {throw Self.invalid}
        let received=try Self.fixedReceiver(y,id:q.registryID,api:q.api,preset:preset,preview:false,origin:origin,holdoff:holdoff,depth:inputDepth,deadline:sharedDeadline)
        let header=Array(x[32..<48])
        let deadline=sharedDeadline
        func lo(_ i:Int)->Int {Int(x[i]&0xffff_ffff)}
        func hi(_ i:Int)->Int {Int(x[i]>>32)}
        guard let source=a.front.preset,let choice=SenseChoice(key:Int(x[13]),preset:source,version:p.version),
              let polls=deadline.polls(hi(40)),x[33]==x[1],x[13]==lo(34),hi(34)==p.testPresetField,
              hi(32)==(holdoff.jointMarker(origin.marker(closed ? inputDepth.success:inputDepth.expiry))|deadline.jointExtra),
              x[16]>0,x[16]<=x[53],x[53]<=x[17],x[17]<=x[18],x[18]-x[53]<32000,
              x[18]<=x[50],x[50]<=x[51],x[51]<=x[19],x[19]<=x[52],x[52]<=x[20],
              x[20]<=x[54],x[54]<=x[21],x[21]<=x[22],x[22]-x[54]<32000,
              x[22]<=x[23],x[23]-x[16]<350000,x[19]<x[20],x[20]-x[19]<deadline.us+10000,
              (1...160).contains(x[26]),(1...160).contains(x[27]),
              [0,0x2322].contains(x[28]),x[29]==0,x[30]==0x640148,x[31]==1 else {throw Self.invalid}
        guard x[48]>=64,x[48]%8==0,x[48]<PXIeCrossStride-PXIeStreamGuard,
              x[49]>0,x[49]<=polls,x[51]-x[50]>=lo(38),
              x[52]-x[50]>=hi(38),x[52]-x[50]<deadline.us+10000,
              [0,2,0x4000].contains(lo(55)),[2,0x3c076].contains(hi(55)),
              TomicInputRoute.valid(lo(56),hi(56),version:p.version),lo(57)==0x10df,hi(57)==0x11df,
              lo(58)>=polls,lo(58)<=PXIeStreamMaxReads,hi(58)>=lo(36),hi(58)<=PXIeStreamMaxWrites,
              [3,5].contains(lo(59)),hi(59)&32 != 0,(x[49]==1)==(lo(59)==5),
              x[62]==0, x[64..<96].allSatisfy({$0==0}) else {throw Self.invalid}
        // Compare the issued receiver and mux commands separately. The
        // prior and returned mux samples in word 62 must both be zero.
        if p.version>=192 {
            guard lo(63)==0x200148,hi(63)==0x6000f else {throw Self.invalid}
        } else if x[63] != 0 {throw Self.invalid}
        if !closed && p.version>=180 {
            guard x[52]<=y[66],y[77]<=x[60],x[60]<=x[20],
                  x[60]-x[52]<8000,x[60]-x[19]<deadline.us+8000,(1...80).contains(x[61]),
                  x[21]<=y[78] else {throw Self.invalid}
        } else {
            guard x[60]==0,x[61]==0,y[66]>=x[21] else {throw Self.invalid}
        }
        // B was parked before A started. B starts and sees state 5 before
        // A arms. Only an output-off notice can release B for event DMA.
        guard y[90]>=x[17],y[64]<=x[18],y[28]<=x[22],
              y[92]>=x[23] else {throw Self.invalid}
        if !closed {
            let report=try InputReport.decode(header,profile:p,choice:choice,transfers:0,replay:replay)
            guard report.expired,report.depth==inputDepth,report.origin==origin,report.holdoff==holdoff,report.deadline==deadline,report.records==x[11],x[24]==0,x[25]==0,
                  hi(59)==hi(44),x[96...].allSatisfy({$0==0}),received.isEmpty else {throw Self.invalid}
            return Check(source:nil,listener:nil,input:report,burstTrigger:nil,recordsA:[],recordsB:[],deltaTicks:0)
        }
        let end=131+inputDepth.eventCapacity
        guard x[23]<=x[24],x[24]<=x[end],x[end]<=x[25],x[25]<=y[92],
              x[25]-x[24]>=hi(99),x[25]-x[24]<50000,x[end-1]<=x[16],y[76]<=x[24],
              x[(end+2)...].allSatisfy({$0==0}),
              x[55]==x[45],x[56]==x[46],x[57]==x[47],x[58]==x[44],x[59]==x[41]
        else {throw Self.invalid}
        let capture=try fixedCapture()
        let audit:FullAnalogAudit
        if let fixture=capture as? PassiveSource {
            audit=try fixture.checked(replay:replay,liveInput:true,jointFixture:true,depth:inputDepth)
        } else {
            audit=try capture.audit(replay:replay)
        }
        let records=audit.records
        guard records.count==slots,received.count==slots,(records+received).allSatisfy({$0.origin==origin}),
              x[48]<records[0].written,x[48]-64<=(records[0].reference-records[0].start)*64 else {throw Self.invalid}
        var reads=0
        for r in records {
            for i in 0..<FullAnalogRecord.windows {reads+=try r.plan(i).reads.count}
        }
        let report=try InputReport.decode(header,profile:p,choice:choice,transfers:reads,replay:replay)
        let delta=Int64(received[slots-1].reference-received[0].reference)-Int64(records[slots-1].reference-records[0].reference)
        let pair=Check(source:nil,listener:nil,input:report,burstTrigger:nil,recordsA:records,recordsB:received,deltaTicks:delta)
        guard report.records==slots,report.depth==inputDepth,report.origin==origin,report.holdoff==holdoff,report.deadline==deadline,
              pair.spacings.count==slots*(slots-1)/2,pair.spacings.allSatisfy({$0.deltaTicks.magnitude<=1})
        else {throw Self.invalid}
        return pair
    }
}

extension PairedAnalogSource {
    // The listener publishes this journal only after closing its DMA
    // link, before A is released to start its own timestamp transfer.
    static func burstReceiver(_ y:[UInt64],id:String,api:UInt64,preview:Bool) throws -> [FullAnalogRecord] {
        func lo(_ i:Int)->Int { Int(y[i]&0xffff_ffff) }
        func hi(_ i:Int)->Int { Int(y[i]>>32) }
        guard let layout=y.first.flatMap(JointStepLayout.init(word:)),y.count==layout.words,
              (0x516000c3...UInt64(PXIeStampAPI)).contains(api),y[0]==layout.word(api) else {throw invalid}
        let depth=layout.depth,n=layout.count,end=layout.finish,ord=layout.ordinals
        let front=layout.front,meta=layout.meta,trace=layout.trace,tail=layout.tail
        let prior=try JointSeriesPass.rearm(y[tail+1],api:api,count:n)
        guard y[1]>0,"0x"+String(y[1],radix:16)==id,
              JointSeriesPass.front(y,layout:layout,api:api),
              Array(y[2..<16])==[3,UInt64(layout.words),UInt64(depth.span),
                  UInt64(PXIeCrossPreTicks),UInt64(PXIeCrossPostTicks),UInt64(PXIeDepthPre),
                  UInt64(PXIeDepthPost),UInt64(layout.pages),1,UInt64(n),y[12],0,0,y[15]],
              y[15]==0 || (y[15]==PXIePulseClosed && n==4 && api>=PXIePulseClockAPI &&
                            y[12]==PXIeWidePilotFront && y[tail+1] != 0),
              y[(ord+n)..<tail].allSatisfy({$0==0}),
              !preview || y[front..<meta].allSatisfy({$0==0}) else {throw invalid}
        let before=hi(17),active=lo(19),after=hi(20)
        func status(_ v:Int)->Bool {before==2 && [0x3c077,0x3c076].contains(v)}
        let matches=(active==0x10108 || (active==before && before != 0x4000)) && [0,0x6000f].contains(hi(19))
        let validRoute = prior==0
            ? [0,2,0x4000].contains(before) && (matches || (status(active) && hi(19)==0)) &&
                (after==before || after==0x4000 || status(after))
            : before==0x3c076 && [0x3c077,0x3c076].contains(active) && hi(19)==0 && after==0x3c076
        guard lo(16)==9,hi(16)==1,lo(17)==0,y[18]==0,validRoute,lo(20)==0,
              y[21]==0xffff_ffff_0000_0000,y[22]==0,lo(23)==6,hi(23)==3,
              y[26]==0,y[27]==0,y[29]==0,y[30]==UInt64.max,y[31]==UInt64.max else {throw invalid}

        let polls=lo(39),idle=lo(52),serial=hi(52),config=lo(53)
        guard ((n+1)...384).contains(polls),(UInt64(n)..<UInt64(polls)).contains(y[tail]),
              (3...384).contains(idle),serial>=4,config>=4,hi(53)&3==2,
              lo(34)==97+polls+idle+serial+config+4*Int(y[tail]),lo(34)<=PXIeStreamMaxReads,
              hi(34)==50+2*(polls+idle)+Int(y[tail]),hi(34)<=PXIeStreamMaxWrites else {throw invalid}
        guard y[32]==10<<32,lo(33)==0x7fff,hi(33)==1,y[36]==0,lo(37)==1,
              lo(38)==10,hi(38)==1,y[40]==0,y[41]==n,y[42]==0,y[43]==n,lo(44)==0xc03,hi(44)==1,
              y[45]==0xd3,y[46]==0xffff_0000_ffff,lo(47) & ~0x40000==0x402,hi(47) & ~0x40000==0x402,
              lo(48)==hi(48),[0,4].contains(lo(48)),[0,2].contains(lo(49)),hi(49)==16,
              lo(49)==lo(50),[0xd3,0x13].contains(hi(50)),lo(51)==0x8e0,hi(51)==0x80000440,
              lo(54)==PXIeRecordPoints,hi(54)==depth.span,y[55]==1,y[56]==0xf004,
              (2...8).contains(y[57]),y[62]==0,y[63]==0 || (prior != 0 && y[63]==4) else {throw invalid}

        // The controller stores only its first eight changes, including
        // brief pre/posttrigger states. The latch ordinals are separate.
        var last=0,at=0,mask=0,firstWait=0
        var history=[(Int,Int)]()
        for i in 0..<8 {
            let code=i%2==0 ? lo(58+i/2):hi(58+i/2)
            if i>=y[57] {guard code==0 else {throw invalid};continue}
            let state=code&255,index=code>>8
            guard [3,5,6,10].contains(state),state != last,last != 10,
                  index>at,index<=polls,i != 0 || (state==hi(37) && index==1),
                  firstWait>0 || state==3 || state==5 else {throw invalid}
            if firstWait==0 && state==5 {firstWait=index}
            mask|=1<<state
            last=state
            at=index
            history.append((index,state))
        }
        guard firstWait==y[ord],hi(39)&0x420==0x420,hi(39) & ~0x468==0,
              mask&hi(39)==mask,(last==10 ? at==polls && mask==hi(39):y[57]==8 && at<polls),
              y[24]>0,y[24]<=y[25],y[25]<=y[64],y[64]<y[end-2],y[end-2]<y[end],y[end]<=y[end+1],
              y[end+1]<=y[end+5],y[end+5]<=y[end+6],y[end+6]<=y[end+3],y[end+3]<y[end+4],y[end+4]<=y[28],
              y[28]-y[24]==y[35],y[35]<layout.setupLimit,y[end]-y[25]<layout.armLimit,
              y[end+6]-y[end+1]<PXIeBarrierLimitUS,(1...PXIeBarrierMaxPolls).contains(Int(clamping:y[end+7])),
              y[end+4]-y[end+3]<50000,y[end+2]==n else {throw invalid}
        let timing=try DMAEvents(card:"B",id:id,link:Array(y[meta..<(meta+16)]),details:Array(y[(meta+16)..<trace]),
                                 trace:Array(y[trace..<ord]),previousReference:prior,routed:true,depth:depth,
                                 sharedBurstReceiver:true,jointRepeat:prior != 0)
        let window=timing.hostWindowUS
        guard timing.verified,timing.deferred==true,timing.statusAtCompletion==0xc03,
              timing.changedWords==4*n,timing.observedBytes==32*n,timing.tagMask==0x9c,timing.segments.count==n,
              window.count==2,window[0]>=y[24],window[0]<=y[25],window[1]>=y[end+3],window[1]<=y[end+4],
              (1..<50000).contains(timing.dma.busMasterWindowUS),
              y[end+4]-y[end+3]>=UInt64(timing.dma.busMasterWindowUS),
              window[1]-window[0]<=UInt64(timing.dma.elapsedUS),timing.dma.elapsedUS<=y[35] else {throw invalid}
        var records=[FullAnalogRecord]()
        for j in 0..<n {
            let slot=64+2*j,raw=y[slot+1],ordinal=y[ord+j]
            let r=try FullAnalogRecord(receiver:timing.segments[j],after:records.last?.reference,
                                       cursor:raw,depth:depth,ordinal:j+1,sharedSteps:true)
            guard ordinal>0,ordinal<polls,j==0 || (y[slot]>y[slot-2] && ordinal>y[ord+j-1]),
                  y[slot]<y[end],raw<64*PXIeBurstMaxTicks,raw<=(r.reference-r.start)*64,
                  (last != 10 && ordinal>at) || history.last(where:{$0.0<=ordinal})?.1==5
            else {throw invalid}
            if let prior=records.last,r.reference-prior.reference<15000000 {throw invalid}
            records.append(r)
        }
        guard y[tail+1]==0 || JointSeriesPass(ticket:y[tail+1],records:records,api:api) != nil,
              records[n-1].reference-records[0].start+UInt64(PXIeCrossPostTicks)<=(y[end]-y[25])*200+512
        else {throw invalid}
        return records
    }

    /// Four time windows measured on A. High words cannot be present
    /// on a non-pulse train, a stale API or only one member of a pair.
    static func checkPulse(_ x:[UInt64],_ y:[UInt64],api:UInt64) throws {
        guard x.count>=32,y.count==x.count else {throw invalid}
        if x[30]>>32==0 {
            guard y[15]==0,x[26...29].allSatisfy({$0>>32==0}) else {throw invalid}
            return
        }
        guard api>=PXIePulseClockAPI,api<=PXIeStampAPI,x.count==PXIeJointBurstWords,
              x[30]>>32==PXIePulseClosed,y[15]==PXIePulseClosed,
              x[12]==PXIeWidePilotFront,x[12]==y[12],x[13]==34,y[13]==0,
              x[159] != 0,x[159]>>61==y[159]>>61 else {throw invalid}
        for i in 0..<4 {
            let word=x[26+i]>>32
            let start=(x[60+12*i]&0xffffffff)+(word&65535)
            let length=word>>16
            guard length>=PXIePulseSettleUS+30000,length<PXIePulseMaxUS,
                  start+length<=x[62+12*i]&0xffffffff else {throw invalid}
        }
    }

    private func burstCheck(_ left:TomicProfile,_ right:TomicProfile) throws -> Check {
        let x=a.words,y=b.words
        guard let layout=stepLayout else {throw Self.invalid}
        let n=layout.count,end=layout.finish,tail=layout.tail
        let v=Array(x[32..<tail])
        guard v[0]==(UInt64(layout.train.marker)<<32)|left.api,v[1]==x[1],let trigger=burstTrigger,
              left.testPresetField==right.testPresetField,
              x[tail+1]>>61<=UInt64(JointSeriesPass.limit) || trigger.key==34,
              v[2]==(UInt64(left.testPresetField)<<32)|UInt64(trigger.key) else {throw Self.invalid}
        let prior=try JointSeriesPass.rearm(x[tail+1],api:left.api,count:n)
        // A is the internal comparator source. B is always a digital receiver.
        let pilot=left.api>=PXIePilotReturnAPI && left.testPresetField==Int(PXIeWidePilotFront)
        guard !pilot || x[tail+1] != 0 else {throw Self.invalid}
        try Self.checkPulse(x,y,api:left.api)
        let steps=try BurstSource.decodeSteps(v,profile:left,depth:layout.depth,localSteps:a.table.version>=243,
                                               jointPrevious:prior,widePilot:pilot)
        let received=try Self.burstReceiver(y,id:right.registryID,api:left.api,preview:false)
        let r=steps.records
        let t=steps.events.hostWindowUS
        // In particular, reject an old A ticket reused to complete B. It
        // predates the full train of references.
        guard t[0]<=x[16],x[16]<=x[14],x[14]<=x[17],x[17]<=x[18],x[18]<=x[19],
              x[19]<x[20],x[20]<=x[15],x[15]<=x[21],x[21]<=x[22],x[22]<=x[23],
              x[23]<=x[24],x[24]<=t[1],t[1]<=x[25],x[25]>x[24],x[25]-x[24]<50000,
              x[25]-x[24]>=UInt64(steps.events.dma.busMasterWindowUS),
              x[18]-x[14]<32000,x[22]-x[15]<32000,x[23]-x[16]<layout.armLimit,
              x[20]-x[19]<layout.train.armLimit,(1...160).contains(x[26]&0xffffffff),(1...160).contains(x[27]&0xffffffff),
              x[28]&0xffffffff==0 || x[28]&0xffffffff==0x2322,x[29]&0xffffffff==0,x[30]&0xffffffff==0x640148,
              x[31]==1 || (prior != 0 && x[31]==0x4_0000_0001),
              x[14]-x[16]>=v[28]&0xffff_ffff,x[20]-x[16]>=v[13]>>32,
              x[tail]>=v[28]>>32,x[tail]%8==0,x[tail]<64*PXIeBurstMaxTicks,
              x[tail]<=(r[0].reference-r[0].start)*64 else {throw Self.invalid}
        guard y[24]>=x[17],y[64]<=x[18],x[19]<=y[66],y[end-2]<=x[20],y[end+6]>=x[21],
              y[end+4]<=y[28],y[28]<=x[22],y[end+4]<=x[24] else {throw Self.invalid}
        let delta=Int64(received[n-1].reference-received[0].reference)-Int64(r[n-1].reference-r[0].reference)
        let check=Check(source:nil,listener:nil,input:nil,burstTrigger:trigger,recordsA:r,recordsB:received,deltaTicks:delta)
        _=try JointSeriesPass.metadata(self,check)
        guard check.spacings.count==n*(n-1)/2,check.spacings.allSatisfy({$0.deltaTicks.magnitude<=1}) else {throw Self.invalid}
        return check
    }
}
