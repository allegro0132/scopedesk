import CryptoKit
import Foundation

/// All records of one hardware trigger run. The folder has the unchanged
/// raw DMA columns and the settings, scales and receipt of each record,
/// so it opens again like the run itself. A grouped run stores the listener
/// below the source and publishes both through a single directory rename.
enum RecordFile {
    static let format="ScopeDesk.Records.1",fullSlots="ScopeDesk.Records.2",manifest="records.json",codes="samples.i16le"
    static let groups="ScopeDesk.Records.3",receiver="receiver"
    static let single="ScopeDesk.Records.4", linked="ScopeDesk.Records.5"
    static func tag(_ s:LiveRefSettings)->String {
        s.io.oneChannel != nil ? single:s.grouped ? groups:s.io.bus != nil ? linked:s.paged ? fullSlots:format
    }
    private static func layout(_ s:LiveRefSettings)->String {
        if let one=s.io.oneChannel {return "CH\(one.input) int16 LE, signed 10-bit << 6, raw DMA columns 0 1 2 3"}
        return RecordStorage.layout(s.io.divider)
    }
    private static func rate(_ s:LiveRefSettings)->Int {
        s.io.oneChannel==nil ? RecordStorage.sampleRate(s.io.divider):Int(OneChannel.hz)
    }
    static var invalid:ScopeError {ScopeError("Saved trigger records are damaged or incomplete")}

    /// Panel outputs are left out: a replay never drives a connector.
    struct Setup:Codable {
        let id:FleetBinding
        let input:Int
        let rising:Bool
        let steps,points,position,hysteresis:Int
        let dual:Bool
        let holdoff:Int
        let source,reject:UInt32
        let bus:UInt32?
        let divider:Int
        let bandMHz:UInt32?
        let sampledInput:Int?
        let loadMask:Int?
        let correction:LiveRefCorrection?

        init(_ s:LiveRefSettings)throws {
            guard s.io.clockInput==nil,!s.diagnostic,s.hold,s.batch else {throw invalid}
            id=s.id;input=s.input;rising=s.rising;steps=s.steps;points=s.points;position=s.position
            hysteresis=s.hysteresis.rawValue;dual=s.dual;holdoff=s.holdoff.rawValue
            source=s.io.source.rawValue;reject=s.io.reject.rawValue;bus=s.io.bus?.rawValue
            divider=s.io.divider;bandMHz=s.io.bandMHz;correction=s.correction
            sampledInput=s.io.oneChannel?.input
            loadMask=s.loadMask==0 ? nil:s.loadMask
        }
        func settings(grouped:Bool=false,linked:Bool=false)throws->LiveRefSettings {
            guard LiveRefSettings.recordSizes.contains(points),(0...1000).contains(position),
                  (0...1).contains(input),(-100...100).contains(steps),
                  let width=InputHysteresis(rawValue:hysteresis),let wait=InputHoldoff(rawValue:holdoff),
                  let source=LiveRefIO.Source(rawValue:source),let reject=LiveRefIO.Reject(rawValue:reject) else {throw invalid}
            var s=LiveRefSettings(id:id,input:input,rising:rising,steps:steps,points:points,hold:true,batch:true,
                                  correction:correction,hysteresis:width,dual:dual,holdoff:wait)
            s.position=position
            s.loadMask=loadMask ?? 0
            s.compactGroup=grouped && !s.paged
            if let bus {
                guard grouped || linked,let role=LiveRefIO.Bus(rawValue:bus) else {throw invalid}
                s.io.bus=role
            }
            s.io.source=source
            s.io.reject=reject
            s.io.divider=divider
            s.io.bandMHz=bandMHz
            if let sampledInput {
                guard let one=OneChannel(sampledInput),bus==nil else {throw invalid}
                s.io.oneChannel=one
            }
            guard s.choice != nil else {throw invalid}
            return s
        }
    }
    struct Record:Codable {
        let ordinal,segment:Int
        let triggerSample:Double
        let timing:AnalogTiming
        let header:[UInt64]
        let cycle:LiveRefCycle?
        let event:RecordRing.Event?
        // Only individual arms following a short multi-record run.
        let continuedTrigger:Int?
        let arm:RecordArm?
    }
    struct Manifest:Codable {
        let format:String
        let created:Date
        let sampleRateHz:Int
        let layout:String
        let setup:Setup
        let scales:[CenteredLevels.Scale]
        let activeMV,rearmMV:Double
        let tableSHA256:String?
        let counters:RecordRing.Counters?
        let quad:QuadCalibration?
        let internalReferenceHz:Double?
        let sha256:String
        let records:[Record]
    }

    /// A stored full slot must still identify the same trigger. Rebuild
    /// the coordinate from the timing tags, not from a floating-point
    /// position in the manifest. File access never touches a live card.
    private static func position(_ s:LiveRefSettings,_ record:Record)throws->Double {
        let h=record.header,t=record.timing,mask:UInt64=(1<<61)-1
        guard h.count==PXIeLiveRefWords,let event=record.event,record.ordinal>0,
              event.number>0,event.missed>=0,event.missed<event.number,event.record>=0,event.run>=0,
              event.record<(RecordRing.Buffer.circular.total(s.points) ?? 0),event.backlog>=0,event.dmaUS>=0,
              event.armedUS<=event.observedUS,event.observedUS<=event.readUS,event.readUS<=event.publishedUS,
              h[0]==UInt64(PXIeRecordRingSignature)|UInt64(PXIeRecordRingProtocol)<<32,
              h[1]==s.id.registryID,h[2]==(try s.request(record.ordinal,multiRecord:true)),
              s.io.oneChannel==nil || h[21]==UInt64(s.io.key),
              h[16]>>61==2,h[17]>>61==3,h[18]>>61==7,h[20]>>61==4,
              h[15]==t.referenceTicks,h[17]&mask==h[15],h[18]&mask==h[15],
              let written=Int(exactly:h[22]),written<1<<56,written%64==0 else {throw invalid}
        let start=h[16]&mask
        guard start>0,h[15]>start,h[15]-start<1<<49,h[15]-start>=UInt64(s.leadTicks) else {throw invalid}
        let expected=(h[15]-start+UInt64(s.trailTicks))/UInt64(s.io.divider)
        guard (expected...expected+8).contains(h[22]/64),
              h[20]&mask==h[22]/64 || h[20]&mask==h[22]/64 & 0xffffffff else {throw invalid}
        if s.io.coarse || (s.io.oneChannel != nil && h[23]==UInt64(PXIeQuadReferenceTag)) {
            guard h[19]==0,t==AnalogTiming(digitalStart:start,reference:h[15],divisor:s.io.divider,limit:1<<49) else {throw invalid}
        } else {
            guard h[19]>>61==5,t.minCode>=60,t.maxCode<=200,t.minCode<t.maxCode,
                  t==AnalogTiming(start:start,reference:h[15],fine:h[19]&mask,bounds:t.minCode...t.maxCode,
                                  divisor:s.io.divider,triggered:true) else {throw invalid}
        }
        if !s.paged {
            guard s.grouped || s.io.oneChannel != nil,(1...4).contains(event.transfers),
                  h[3]==UInt64(s.points/2)|UInt64(event.transfers)<<32 else {throw invalid}
            return (Double(s.visibleBefore)+2*t.groupFraction)*Double(s.density)
        }
        let slot=try RecordRing.Slot(s,t,written:written)
        guard event.transfers==slot.pages+1,h[3]==UInt64(s.points/2)|UInt64(slot.pages+1)<<32 else {throw invalid}
        return slot.trigger*Double(s.density)
    }

    private static func quadScales(_ s:LiveRefSettings,_ scales:[CenteredLevels.Scale],_ digest:String?)->Bool {
        guard let one=s.io.oneChannel else {return true}
        guard scales.count==2,scales[one.input].columns==OneChannel.order,
              let digest,digest.utf8.count==64,
              digest.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}) else {return false}
        return scales.enumerated().allSatisfy {i,scale in
            scale.input==i && (24576...40960).contains(scale.offsetDAC) &&
            scale.mvPerCode>0 && scale.mvPerCode<10 && abs(scale.zeroMV)<500
        }
    }

    /// Use the live decoder's 10-bit alignment rule even if an external
    /// writer recomputed the file checksum after changing the packing.
    private static func checkWords(_ bytes:Data)throws {
        try bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            guard let p=raw.bindMemory(to:UInt8.self).baseAddress,raw.count>0 else {throw invalid}
            let packet=Int(PXIeRecordRingPacketBytes)
            for at in stride(from:0,to:raw.count,by:packet) {
                try Task.checkCancellation()
                guard PXIeRecordRingCodes(p+at,UInt32(min(packet,raw.count-at))) != 0 else {throw invalid}
            }
        }
    }

    private static func check(_ history:LiveRefHistory)throws {
        guard let first=history.frames.first else {throw invalid}
        let s=first.settings
        if s.io.oneChannel != nil {
            let tag=first.internalQuadReference ? first.header[23]:0
            guard quadScales(s,first.scales,first.tableSHA256),first.quad?.qualified ?? true,
                  history.frames.allSatisfy({$0.header.count==PXIeLiveRefWords && $0.header[23]==tag})
            else {throw invalid}
            if first.internalQuadReference {
                guard QuadReference.accepts(s),history.frames.count<=QuadReference.buffer.limit,
                      let totals=history.stream,totals.arms==1,totals.received==history.frames.count,
                      totals.triggers==totals.received,totals.discarded==0,totals.overwritten==0,
                      totals.restarts==0 else {throw invalid}
                for (i,frame) in history.frames.enumerated() {
                    guard frame.quad==nil,frame.ordinal==first.ordinal,frame.event?.run==0,
                          frame.event?.number==i+1,frame.event?.record==i,frame.event?.missed==0 else {throw invalid}
                }
            }
        }
        guard s.grouped else {
            guard history.frames.allSatisfy({$0.recordArm==nil}) else {throw invalid}
            return
        }
        guard history.frames.count%s.segments==0,history.frames.count<=RecordGroupPlan.capacity(s),
              let totals=history.stream,totals.overwritten==0,totals.discarded>=0,
              totals.triggers>=totals.received,totals.triggers-totals.received==totals.discarded,
              totals.received>=history.frames.count,totals.received<=Int(UInt32.max)*2,
              history.frames.last?.id==totals.received else {throw invalid}
        var previous:LiveRefFrame?
        for (i,f) in history.frames.enumerated() {
            guard let proof=f.recordArm,let e=f.event,f.settings==s,f.header.count==PXIeLiveRefWords,
                  f.segment==i%s.segments,e.run==0,e.record==i%s.armRecords,e.missed==0,e.armedUS==proof.armedUS,
                  e.number>0,e.number<=totals.received,f.cycle==nil,f.continuedTrigger==nil else {throw invalid}
            try proof.verify(s,ordinal:f.ordinal,count:s.armRecords,fixture:proof.testOnUS>0)
            if let a=previous,let last=a.recordArm {
                let same=i%s.armRecords != 0
                guard f.id==a.id+1,f.header[14]==a.reference,f.reference>a.reference,
                      f.ordinal==a.ordinal+(same ? 0:1),same ? last==proof:last.stoppedUS<proof.armedUS,
                      f.segment==0 || f.reference-a.reference+(s.io.bus == .listener ? 1:0)>=s.holdoffTicks
                else {throw invalid}
            }
            previous=f
        }
    }
    private static func match(_ source:LiveRefHistory,_ listener:LiveRefHistory?)throws {
        guard var s=source.frames.first?.settings else {throw invalid}
        if s.io.bus==nil {guard listener==nil else {throw invalid};return}
        guard s.io.bus == .source,let listener,let rx=listener.frames.first?.settings,
              listener.frames.count==source.frames.count else {throw invalid}
        s.io.bus=nil
        let plan=try LiveBusPlan(s,listener:rx.id,listenerLoad:rx.loadMask)
        guard plan.source==source.frames.first?.settings,plan.listener==rx else {throw invalid}
        var cursor=RecordGroupCursor()
        for (a,b) in zip(source.frames,listener.frames) {
            guard a.segment==b.segment else {throw invalid}
            if a.settings.grouped {
                guard let tx=a.recordArm,let rx=b.recordArm,tx.matches(rx),a.id==b.id else {throw invalid}
            } else {
                guard a.event==nil,b.event==nil,LiveBusTiming.Origin(a,b) != nil else {throw invalid}
            }
            try cursor.accept(a.reference,b.reference)
        }
    }
    /// Publishes the complete folder or nothing.
    static func save(_ history:LiveRefHistory,listener:LiveRefHistory?=nil,in root:URL)throws->URL {
        try check(history)
        if let listener {try check(listener)}
        try match(history,listener)
        if let listener,let a=history.frames.first {
            try RecordStorage.prepare(at:root,bytes:(history.frames.count+listener.frames.count)*a.settings.points*4)
        }
        return try saveMember(history,listener:listener,in:root)
    }
    private static func saveMember(_ history:LiveRefHistory,listener:LiveRefHistory?,in root:URL)throws->URL {
        guard let first=history.frames.first,let last=history.frames.last,
              history.frames.allSatisfy({$0.hit && $0.settings==first.settings && $0.scales==first.scales &&
                  $0.activeMV==first.activeMV && $0.rearmMV==first.rearmMV && $0.tableSHA256==first.tableSHA256 &&
                  $0.bytes.count==first.settings.points*4 && $0.quad==first.quad}),
              first.quad?.matches(first.settings,digest:first.tableSHA256,ordinal:first.ordinal,scales:first.scales) ?? true else {throw invalid}
        let s=first.settings,setup=try Setup(s)
        try RecordStorage.prepare(at:root,bytes:history.frames.count*s.points*4)
        let tag=UUID().uuidString,fs=FileManager.default
        let part=root.appendingPathComponent(".partial-\(tag)",isDirectory:true)
        let target=root.appendingPathComponent("Records-\(s.id.label)-\(first.label)-\(last.label)-\(tag.prefix(8))",isDirectory:true)
        try fs.createDirectory(at:part,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        do {
            let raw=part.appendingPathComponent(codes)
            guard fs.createFile(atPath:raw.path,contents:nil,attributes:[.posixPermissions:0o600]) else {throw invalid}
            let file=try FileHandle(forWritingTo:raw)
            defer {try? file.close()}
            var hash=SHA256()
            for frame in history.frames {
                try Task.checkCancellation()
                // A single slot can exceed the limit of one file write.
                let chunk=4<<20
                for at in stride(from:0,to:frame.bytes.count,by:chunk) {
                    try Task.checkCancellation()
                    let block=frame.bytes[at..<min(at+chunk,frame.bytes.count)]
                    hash.update(data:block)
                    try file.write(contentsOf:block)
                }
            }
            try file.synchronize()
            let list=try history.frames.map {frame in
                guard let timing=frame.timing else {throw invalid}
                let record=Record(ordinal:frame.ordinal,segment:frame.segment,triggerSample:frame.zero,timing:timing,
                              header:frame.header,cycle:frame.cycle,event:frame.event,continuedTrigger:frame.continuedTrigger,arm:frame.recordArm)
                if s.paged || s.grouped || s.io.oneChannel != nil {guard try position(s,record)==frame.zero else {throw invalid}}
                return record
            }
            let info=Manifest(format:Self.tag(s),created:Date(),sampleRateHz:rate(s),
                layout:layout(s),setup:setup,scales:first.scales,activeMV:first.activeMV,
                rearmMV:first.rearmMV,tableSHA256:first.tableSHA256,counters:history.stream,quad:first.quad,
                internalReferenceHz:first.internalQuadReference ? QuadReference.nominalHz:nil,
                sha256:RecordStorage.hex(hash.finalize()),records:list)
            let json=JSONEncoder()
            json.outputFormatting=[.sortedKeys]
            json.dateEncodingStrategy = .iso8601
            try json.encode(info).write(to:part.appendingPathComponent(manifest),options:.withoutOverwriting)
            if let listener {
                let peer=try saveMember(listener,listener:nil,in:part)
                try fs.moveItem(at:peer,to:part.appendingPathComponent(receiver,isDirectory:true))
            }
            try fs.moveItem(at:part,to:target)
            return target
        } catch {try? fs.removeItem(at:part);throw error}
    }

    /// Checks the digest and every place in the file before use. This never
    /// contacts a card or applies today's calibration to old records.
    static func open(_ folder:URL)throws->LiveRefHistory {try openGroup(folder).source}
    static func openGroup(_ folder:URL)throws->(source:LiveRefHistory,listener:LiveRefHistory?) {
        let tx=try openMember(folder)
        var rx:LiveRefHistory?
        if tx.frames.first?.settings.io.bus == .source {
            let peer=folder.appendingPathComponent(receiver,isDirectory:true)
            let info=try peer.resourceValues(forKeys:[.isDirectoryKey,.isSymbolicLinkKey])
            guard info.isDirectory==true,info.isSymbolicLink != true else {throw invalid}
            rx=try openMember(peer)
        }
        try match(tx,rx)
        return (tx,rx)
    }
    private static func openMember(_ folder:URL)throws->LiveRefHistory {
        let json=JSONDecoder()
        json.dateDecodingStrategy = .iso8601
        func regular(_ name:String,limit:Int)throws->URL {
            let url=folder.appendingPathComponent(name)
            let info=try url.resourceValues(forKeys:[.isRegularFileKey,.isSymbolicLinkKey,.fileSizeKey])
            guard info.isRegularFile==true,info.isSymbolicLink != true,
                  let length=info.fileSize,length>0,length<=limit else {throw invalid}
            return url
        }
        let info=try json.decode(Manifest.self,from:Data(contentsOf:regular(manifest,limit:32<<20)))
        let settings=try info.setup.settings(grouped:info.format==groups,linked:info.format==linked),size=settings.points*4
        guard info.format==tag(settings),info.scales.count==2,!info.records.isEmpty,
              info.quad?.matches(settings,digest:info.tableSHA256,ordinal:info.records[0].ordinal,scales:info.scales) ?? true,
              quadScales(settings,info.scales,info.tableSHA256),info.quad?.qualified ?? true,
              settings.io.oneChannel==nil || info.records.allSatisfy({$0.event != nil && $0.continuedTrigger==nil && $0.cycle==nil}),
              info.records.count<=(settings.grouped ? RecordGroupPlan.capacity(settings):RecordRing.Memory.mib2048.slots(settings.points)),
              info.sampleRateHz==rate(settings),
              info.layout==layout(settings) else {throw invalid}
        // Keep the verified samples independent of later edits or truncation
        // of the original file. A whole slot may exceed one read(2) call.
        let total=size*info.records.count
        let file=try FileHandle(forReadingFrom:regular(codes,limit:total))
        defer {try? file.close()}
        guard try file.seekToEnd()==UInt64(total) else {throw invalid}
        try file.seek(toOffset:0)
        var hash=SHA256()
        let frames=try info.records.enumerated().map {i,record -> LiveRefFrame in
            try Task.checkCancellation()
            let t=record.timing
            guard record.ordinal>0,record.ordinal<=Int(UInt32.max),record.header.count==settings.headerWords,(0..<settings.segments).contains(record.segment),
                  t.divisor==settings.io.divider,t.groupDenominator>0,(0..<t.groupDenominator).contains(t.groupNumerator)
            else {throw invalid}
            if settings.paged || settings.grouped || settings.io.oneChannel != nil,i>0 {
                let last=info.records[i-1]
                guard let a=last.event,let b=record.event,b.number>a.number,
                      b.publishedUS>=a.publishedUS,record.header[14]==last.timing.referenceTicks,
                      record.ordinal>last.ordinal || (record.ordinal==last.ordinal &&
                        b.number-a.number-1==b.missed && (b.run>a.run || (a.run==b.run && b.record>a.record))) else {throw invalid}
            }
            var bytes=Data(capacity:size)
            while bytes.count<size {
                try Task.checkCancellation()
                guard let part=try file.read(upToCount:min(size-bytes.count,4<<20)),!part.isEmpty else {throw invalid}
                hash.update(data:part)
                bytes.append(part)
            }
            if settings.io.oneChannel != nil {try checkWords(bytes)}
            var frame=LiveRefFrame(settings:settings,ordinal:record.ordinal,scales:info.scales,activeMV:info.activeMV,
                rearmMV:info.rearmMV,timing:t,header:record.header,bytes:bytes,
                cycle:record.cycle,segment:record.segment,tableSHA256:info.tableSHA256)
            frame.event=record.event
            frame.recordArm=record.arm
            frame.quad=info.quad
            guard info.internalReferenceHz==(frame.internalQuadReference ? QuadReference.nominalHz:nil)
            else {throw invalid}
            if let number=record.continuedTrigger {
                guard let totals=info.counters,!settings.paged,RecordRing.supports(settings),
                      record.event==nil,number>0,number<=totals.triggers,
                      i==0 || info.records[i-1].ordinal<record.ordinal else {throw invalid}
                frame.continuedTrigger=number
            } else if i>0 && info.records[i-1].continuedTrigger != nil {throw invalid}
            if (settings.grouped || settings.io.oneChannel != nil) && !settings.paged {
                guard frame.zero==(try position(settings,record)) else {throw invalid}
            }
            if settings.paged {
                frame.slotZero=try position(settings,record)
                frame.slotIdentity=UUID()
            }
            guard frame.zero==record.triggerSample else {throw invalid}
            return frame
        }
        guard RecordStorage.hex(hash.finalize())==info.sha256 else {throw invalid}
        let history=try LiveRefHistory(saved:frames,counters:info.counters)
        try check(history)
        return history
    }
}

extension QuadReference {
    /// Keep at most four small reference records. The report can be encoded
    /// independently. Neither measurement nor a successful fit writes a file.
    struct Measurement:Sendable {
        typealias Arm=(frames:[LiveRefFrame],counters:RecordRing.Counters)
        private let first:Arm
        private var rearm:Arm?
        private(set) var survey:Survey
        var count:Int {first.frames.count+(rearm?.frames.count ?? 0)}

        init(_ s:LiveRefSettings,_ initial:Arm)throws {
            survey=try Survey(s,frames:initial.frames)
            first=initial
        }
        mutating func confirm(_ s:LiveRefSettings,_ next:Arm)throws {
            try survey.confirm(s,frames:next.frames)
            rearm=next
        }

        /// The original single-arm export remains a plain record folder.
        /// Publish both arms together for a repeated check. Each subfolder
        /// reopens on its own and carries the unmodified raw DMA columns.
        func save(in root:URL)throws->URL {
            guard count>0 else {throw RecordRing.invalid}
            func write(_ arm:Arm,_ parent:URL)throws->URL {
                var history=LiveRefHistory(capacity:buffer.limit,policy:.fill)
                try history.append(arm.frames,arm.counters,seconds:Double(arm.counters.armedUS)*1e-6)
                return try RecordFile.save(history,in:parent)
            }
            guard let rearm,!rearm.frames.isEmpty else {return try write(first,root)}
            try RecordStorage.prepare(at:root,bytes:count*65536*4)
            let fs=FileManager.default,tag=UUID().uuidString
            let part=root.appendingPathComponent(".partial-\(tag)",isDirectory:true)
            let name="Quad-\(survey.binding.label)-CH\(survey.input)-\(survey.bandwidthMHz)MHz-\(tag.prefix(8))"
            let output=root.appendingPathComponent(name,isDirectory:true)
            try fs.createDirectory(at:part,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
            do {
                for (arm,name) in [(first,"first"),(rearm,"rearm")] {
                    try fs.moveItem(at:write(arm,part),to:part.appendingPathComponent(name,isDirectory:true))
                }
                let json=JSONEncoder()
                json.outputFormatting=[.sortedKeys,.prettyPrinted]
                try json.encode(survey).write(to:part.appendingPathComponent("report.json"),options:.withoutOverwriting)
                try fs.moveItem(at:part,to:output)
                return output
            } catch {try? fs.removeItem(at:part);throw error}
        }
    }
}

/// Each producer appends newly verified records before coalescing display updates.
/// The queue never blocks DMA. A slow destination ends the recording explicitly.
final class RecordSpool:@unchecked Sendable {
    struct Batch:Sendable {
        var frames=[LiveRefFrame](),peer=[LiveRefFrame]()
        var counts,other:RecordRing.Counters?
        var bytes=0
        func save(in root:URL)throws->URL {
            let tx=try LiveRefHistory(saved:frames,counters:counts)
            let rx=peer.isEmpty ? nil:try LiveRefHistory(saved:peer,counters:other)
            return try RecordFile.save(tx,listener:rx,in:root)
        }
    }
    private let lock=NSLock()
    private var output:AsyncThrowingStream<Batch,Error>.Continuation?
    private var pending=Batch()
    func begin()->AsyncThrowingStream<Batch,Error> {
        let (stream,sink)=AsyncThrowingStream<Batch,Error>.makeStream(bufferingPolicy:.bufferingOldest(2))
        lock.withLock {
            precondition(output==nil)
            output=sink
        }
        return stream
    }
    private func flush() {
        guard !pending.frames.isEmpty,let output else {return}
        let batch=pending
        pending=Batch()
        if case .dropped=output.yield(batch) {
            output.finish(throwing:ScopeError(L("Recording interrupted. Only the contiguous prefix was saved.")))
            self.output=nil
        }
    }
    func finish() {
        lock.withLock {
            flush()
            output?.finish()
            output=nil
            pending=Batch()
        }
    }
    func append(_ history:LiveRefHistory,after prior:Int,peer:LiveRefHistory?=nil) {
        let n=history.hits-prior
        guard n>0 else {return}
        lock.withLock {
            guard let output else {return}
            guard n<=history.frames.count,peer.map({$0.hits==history.hits && n<=$0.frames.count}) ?? true,
                  let last=history.frames.last else {
                flush()
                output.finish(throwing:RecordRing.invalid)
                self.output=nil
                return
            }
            let s=last.settings
            let limit=min(1024,history.capacity,RecordRing.Memory.mib2048.slots(s.points))
            if let previous=pending.frames.last,
               previous.settings != s || prior==0 || pending.frames.count+n>limit ||
               previous.id>=history.frames[history.frames.count-n].id {flush()}
            guard self.output != nil else {return}
            pending.frames.append(contentsOf:history.frames.suffix(n))
            pending.counts=history.stream
            if let peer {
                pending.peer.append(contentsOf:peer.frames.suffix(n))
                pending.other=peer.stream
            }
            pending.bytes+=n*s.points*4*(peer==nil ? 1:2)
            if pending.bytes>=64<<20 || pending.frames.count>=limit {flush()}
        }
    }
}
