import CryptoKit
import Foundation

/// All records of one hardware trigger run. The folder has the unchanged
/// codes of both inputs and the settings, scales and receipt of each record,
/// so it opens again like the run itself. Two linked cards are not included.
enum RecordFile {
    static let format="ScopeDesk.Records.1",fullSlots="ScopeDesk.Records.2",manifest="records.json",codes="samples.i16le"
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
        let divider:Int
        let bandMHz:UInt32?
        let correction:LiveRefCorrection?

        init(_ s:LiveRefSettings)throws {
            guard s.io.bus==nil,s.io.clockInput==nil,!s.diagnostic,s.hold,s.batch else {throw invalid}
            id=s.id;input=s.input;rising=s.rising;steps=s.steps;points=s.points;position=s.position
            hysteresis=s.hysteresis.rawValue;dual=s.dual;holdoff=s.holdoff.rawValue
            source=s.io.source.rawValue;reject=s.io.reject.rawValue
            divider=s.io.divider;bandMHz=s.io.bandMHz;correction=s.correction
        }
        func settings()throws->LiveRefSettings {
            guard LiveRefSettings.recordSizes.contains(points),(0...1000).contains(position),
                  (0...1).contains(input),(-100...100).contains(steps),
                  let width=InputHysteresis(rawValue:hysteresis),let wait=InputHoldoff(rawValue:holdoff),
                  let source=LiveRefIO.Source(rawValue:source),let reject=LiveRefIO.Reject(rawValue:reject) else {throw invalid}
            var s=LiveRefSettings(id:id,input:input,rising:rising,steps:steps,points:points,hold:true,batch:true,
                                  correction:correction,hysteresis:width,dual:dual,holdoff:wait)
            s.position=position
            s.io.source=source
            s.io.reject=reject
            s.io.divider=divider
            s.io.bandMHz=bandMHz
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
              h[16]>>61==2,h[17]>>61==3,h[18]>>61==7,h[20]>>61==4,
              h[15]==t.referenceTicks,h[17]&mask==h[15],h[18]&mask==h[15],
              let written=Int(exactly:h[22]),written<1<<56,written%64==0 else {throw invalid}
        let start=h[16]&mask
        guard start>0,h[15]>start,h[15]-start<1<<49,h[15]-start>=UInt64(s.leadTicks) else {throw invalid}
        let expected=(h[15]-start+UInt64(s.trailTicks))/UInt64(s.io.divider)
        guard (expected...expected+8).contains(h[22]/64),
              h[20]&mask==h[22]/64 || h[20]&mask==h[22]/64 & 0xffffffff else {throw invalid}
        if s.io.coarse {
            guard h[19]==0,t==AnalogTiming(digitalStart:start,reference:h[15],divisor:s.io.divider,limit:1<<49) else {throw invalid}
        } else {
            guard h[19]>>61==5,t.minCode>=60,t.maxCode<=200,t.minCode<t.maxCode,
                  t==AnalogTiming(start:start,reference:h[15],fine:h[19]&mask,bounds:t.minCode...t.maxCode,
                                  divisor:s.io.divider,triggered:true) else {throw invalid}
        }
        let slot=try RecordRing.Slot(s,t,written:written)
        guard event.transfers==slot.pages+1,h[3]==UInt64(s.points/2)|UInt64(slot.pages+1)<<32 else {throw invalid}
        return slot.trigger
    }

    /// Publishes the complete folder or nothing.
    static func save(_ history:LiveRefHistory,in root:URL)throws->URL {
        guard let first=history.frames.first,let last=history.frames.last,
              history.frames.allSatisfy({$0.hit && $0.settings==first.settings && $0.scales==first.scales &&
                  $0.activeMV==first.activeMV && $0.rearmMV==first.rearmMV && $0.tableSHA256==first.tableSHA256 &&
                  $0.bytes.count==first.settings.points*4}) else {throw invalid}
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
                              header:frame.header,cycle:frame.cycle,event:frame.event,continuedTrigger:frame.continuedTrigger)
                if s.paged {guard try position(s,record)==frame.zero else {throw invalid}}
                return record
            }
            let info=Manifest(format:s.paged ? fullSlots:format,created:Date(),sampleRateHz:RecordStorage.sampleRate(s.io.divider),
                layout:RecordStorage.layout(s.io.divider),setup:setup,scales:first.scales,activeMV:first.activeMV,
                rearmMV:first.rearmMV,tableSHA256:first.tableSHA256,counters:history.stream,
                sha256:RecordStorage.hex(hash.finalize()),records:list)
            let json=JSONEncoder()
            json.outputFormatting=[.sortedKeys]
            json.dateEncodingStrategy = .iso8601
            try json.encode(info).write(to:part.appendingPathComponent(manifest),options:.withoutOverwriting)
            try fs.moveItem(at:part,to:target)
            return target
        } catch {try? fs.removeItem(at:part);throw error}
    }

    /// Checks the digest and every place in the file before use. This never
    /// contacts a card or applies today's calibration to old records.
    static func open(_ folder:URL)throws->LiveRefHistory {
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
        let settings=try info.setup.settings(),size=settings.points*4
        guard info.format==(settings.paged ? fullSlots:format),info.scales.count==2,!info.records.isEmpty,
              info.records.count<=RecordRing.Memory.mib2048.slots(settings.points),
              info.sampleRateHz==RecordStorage.sampleRate(settings.io.divider),
              info.layout==RecordStorage.layout(settings.io.divider) else {throw invalid}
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
            if settings.paged,i>0 {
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
            var frame=LiveRefFrame(settings:settings,ordinal:record.ordinal,scales:info.scales,activeMV:info.activeMV,
                rearmMV:info.rearmMV,timing:t,header:record.header,bytes:bytes,
                cycle:record.cycle,segment:record.segment,tableSHA256:info.tableSHA256)
            frame.event=record.event
            if let number=record.continuedTrigger {
                guard let totals=info.counters,!settings.paged,RecordRing.supports(settings),
                      record.event==nil,number>0,number<=totals.triggers,
                      i==0 || info.records[i-1].ordinal<record.ordinal else {throw invalid}
                frame.continuedTrigger=number
            } else if i>0 && info.records[i-1].continuedTrigger != nil {throw invalid}
            if settings.paged {
                frame.slotZero=try position(settings,record)
                frame.slotIdentity=UUID()
            }
            guard frame.zero==record.triggerSample else {throw invalid}
            return frame
        }
        guard RecordStorage.hex(hash.finalize())==info.sha256 else {throw invalid}
        return try LiveRefHistory(saved:frames,counters:info.counters)
    }
}
