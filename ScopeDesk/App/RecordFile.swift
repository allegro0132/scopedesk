import CryptoKit
import Foundation

/// All records of one hardware trigger run. The folder has the unchanged
/// codes of both inputs and the settings, scales and receipt of each record,
/// so it opens again like the run itself. Two linked cards are not included.
enum RecordFile {
    static let format="ScopeDesk.Records.1",manifest="records.json",codes="samples.i16le"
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
            guard let width=InputHysteresis(rawValue:hysteresis),let wait=InputHoldoff(rawValue:holdoff),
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

    /// Publishes the complete folder or nothing.
    static func save(_ history:LiveRefHistory,in root:URL)throws->URL {
        guard let first=history.frames.first,let last=history.frames.last,
              history.frames.allSatisfy({$0.hit && $0.settings==first.settings && $0.scales==first.scales &&
                  $0.activeMV==first.activeMV && $0.rearmMV==first.rearmMV && $0.tableSHA256==first.tableSHA256 &&
                  $0.bytes.count==first.settings.points*4}) else {throw invalid}
        let s=first.settings,setup=try Setup(s)
        try DeepBuffer.prepare(at:root,bytes:history.frames.count*s.points*4)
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
                hash.update(data:frame.bytes)
                try file.write(contentsOf:frame.bytes)
            }
            try file.synchronize()
            let list=try history.frames.map {frame in
                guard let timing=frame.timing else {throw invalid}
                return Record(ordinal:frame.ordinal,segment:frame.segment,triggerSample:frame.zero,timing:timing,
                              header:frame.header,cycle:frame.cycle,event:frame.event)
            }
            let info=Manifest(format:format,created:Date(),sampleRateHz:DeepBuffer.sampleRate(s.io.divider),
                layout:DeepBuffer.layout(s.io.divider),setup:setup,scales:first.scales,activeMV:first.activeMV,
                rearmMV:first.rearmMV,tableSHA256:first.tableSHA256,counters:history.stream,
                sha256:DeepBuffer.hex(hash.finalize()),records:list)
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
        let info=try json.decode(Manifest.self,from:Data(contentsOf:folder.appendingPathComponent(manifest)))
        let settings=try info.setup.settings(),size=settings.points*4
        let data=try Data(contentsOf:folder.appendingPathComponent(codes),options:.mappedIfSafe)
        guard info.format==format,info.scales.count==2,!info.records.isEmpty,
              info.records.count<=RecordRing.Memory.mib2048.slots(LiveRefSettings.sizes[0]),
              data.count==size*info.records.count,info.sampleRateHz==DeepBuffer.sampleRate(settings.io.divider),
              info.layout==DeepBuffer.layout(settings.io.divider),
              DeepBuffer.hex(SHA256.hash(data:data))==info.sha256 else {throw invalid}
        let frames=try info.records.enumerated().map {i,record -> LiveRefFrame in
            let t=record.timing
            guard record.header.count==settings.headerWords,(0..<settings.segments).contains(record.segment),
                  t.divisor==settings.io.divider,t.groupDenominator>0,(0..<t.groupDenominator).contains(t.groupNumerator)
            else {throw invalid}
            var frame=LiveRefFrame(settings:settings,ordinal:record.ordinal,scales:info.scales,activeMV:info.activeMV,
                rearmMV:info.rearmMV,timing:t,header:record.header,bytes:data.subdata(in:(i*size)..<((i+1)*size)),
                cycle:record.cycle,segment:record.segment,tableSHA256:info.tableSHA256)
            frame.event=record.event
            guard frame.zero==record.triggerSample else {throw invalid}
            return frame
        }
        return try LiveRefHistory(saved:frames,counters:info.counters)
    }
}
