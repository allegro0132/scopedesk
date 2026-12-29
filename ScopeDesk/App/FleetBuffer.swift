import Foundation
import CryptoKit

/// The physical ID, front-end evidence and reference travel with every
/// segment. Shared capture also requires the complete group of journals.
struct FleetBuffer:Sendable {
    struct Witness:Codable,Equatable,Sendable {
        let id:FleetBinding
        let planID:UUID
        let front:StreamFrontPlan
        let receipt:[UInt64]
        let round:Int
        // Absent in original .pxgroup archives. Each page must also
        // carry the negotiated tag and its independently derived layout.
        var blockReadout:Bool?=nil

        func audit(_ plan:FleetPlan,replay:Bool) throws -> FullAnalogAudit {
            let table=front.table
            guard blockReadout==nil,let spec=plan.buffer,plan.timing == .independent,plan.id==planID,
                  let member=plan.members.first(where:{$0.id==id}),id.valid,
                  front.binding==id.serviceID,table.registryID=="0x"+String(id.registryID,radix:16),
                  table.card=="A",let preset=front.front.preset,
                  member.setup==nil || member.setup?.preset==preset,
                  let depth=spec.depth,receipt.count>=16,receipt[1]==id.registryID,
                  (1...PXIeFullPasses).contains(round) else {throw Self.invalid}
            let key=Int(receipt[2]&0xffff_ffff)
            let bindings=["0x"+String(id.serviceID,radix:16)]
            if spec.analog {
                let input=InputSource(source:"directDMA",table:table,front:front.front,trim:front.trim,
                                      bindings:bindings,receipt:receipt)
                guard InputDepth(marker:receipt[0])==depth,receipt.count==depth.receiptWords,
                      let choice=(member.edge ?? .zero).choice(preset),input.choice==choice,
                      InputOrigin(marker:receipt[0]) == .standard,
                      InputWait(marker:receipt[0]) == .once,round==1 else {throw Self.invalid}
                return try input.auditModule(id.serviceID,replay:replay)
            }
            guard InputDepth(local:receipt[0])==depth,receipt.count==depth.localWords,
                  key==TomicPosition.zero.localKey(preset:preset.field,version:table.version),
                  (depth == .two ? 1+Int(receipt[10]>>40):1)==round else {throw Self.invalid}
            let local=ManualSource(source:"directDMA",table:table,front:front.front,trim:front.trim,
                                   bindings:bindings,receipt:receipt)
            return try local.auditModule(id.serviceID,replay:replay)
        }
        static var invalid:ScopeError {ScopeError("Invalid module recording or local reference")}
    }

    struct Track:Identifiable,Sendable {
        let witness:Witness
        let report:FullAnalogAudit.Summary
        let events:[FullAnalogRecord]
        let retained:[Data]
        // To support deferred saving, also retain the exact physical reads.
        // The coordinator budgets these separately from the display samples.
        fileprivate let pages:[Data]
        var id:FleetBinding {witness.id}
        var file:String {id.label+".dma"}
        var byteCount:Int {retained.reduce(0){$0+$1.count}+pages.reduce(0){$0+$1.count}}

        init(plan:FleetPlan,witness:Witness,replay:Bool,joint:FleetJoint.Evidence?=nil,
             read:(Int,Int)throws->Data,progress:(Int,Int)->Void={_,_ in}) throws {
            try plan.validate()
            let independent=plan.timing == .independent
            guard (joint==nil)==independent else {throw Witness.invalid}
            var audit=try joint?.audit(plan,witness:witness,replay:replay) ?? witness.audit(plan,replay:replay)
            guard audit.records.count==plan.buffer?.segments,let depth=plan.buffer?.depth,
                  audit.layout.allows(depth),audit.totalPages==audit.layout.pages(depth) else {throw Witness.invalid}
            var blocks=[Data]()
            for i in 0..<audit.totalPages {
                try autoreleasepool {
                    let size=audit.layout.pageBytes(at:i)
                    let page=try read(i+1,size)
                    guard page.count==size else {throw Witness.invalid}
                    try audit.accept(page)
                    blocks.append(page)
                    progress(i+1,audit.totalPages)
                }
            }
            (report,retained)=try audit.result()
            events=audit.records
            self.witness=witness
            pages=blocks
        }
        func codes(segment:Int,start:Int,count:Int) throws -> [[Double]] {
            guard retained.indices.contains(segment),count>0,count<=FullAnalogFile.pageSize,
                  start>=0,start<=FullAnalogRecord.groups-count else {throw Witness.invalid}
            return try (0..<2).map {try samples(segment:segment,input:$0,start:2*start,count:2*count)}
        }
        func samples(segment:Int,input:Int,start:Int,count:Int) throws -> [Double] {
            guard retained.indices.contains(segment),(0...1).contains(input),
                  start>=0,start%2==0,count>0,count%2==0,count<=2*FullAnalogRecord.groups-start
            else {throw Witness.invalid}
            return retained[segment].withUnsafeBytes { (src:UnsafeRawBufferPointer) -> [Double] in
                var result=[Double]()
                result.reserveCapacity(count)
                for i in 0..<count {
                    let location=4*start+8*(i/2)+4*input+2*(i%2)
                    let x=src.loadUnaligned(fromByteOffset:location,as:Int16.self)
                    result.append(Double(Int16(littleEndian:x)>>6))
                }
                return result
            }
        }
    }

    let plan:FleetPlan
    let tracks:[Track]
    let clock:FleetClock?
    var parallelDMA:BufferTiming?
    var missing:[FleetBinding] {plan.members.map(\.id).filter {id in !tracks.contains(where:{$0.id==id})}}
    init(plan:FleetPlan,tracks:[Track]) throws {
        try plan.validate()
        guard plan.buffer != nil,!tracks.isEmpty,tracks.count<=plan.members.count,
              tracks.map(\.id)==plan.ordered.map(\.id).filter(Set(tracks.map(\.id)).contains),
              tracks.allSatisfy({$0.witness.planID==plan.id && $0.retained.count==plan.buffer?.segments})
        else {throw Witness.invalid}
        clock=plan.timing == .sharedStart ?
            try FleetJoint.Evidence(plan,tracks.map(\.witness),replay:true).clock:nil
        self.plan=plan
        self.tracks=tracks
    }
    struct SignalKey:Equatable,Sendable {
        let plan:UUID
        let module:FleetBinding
        let segment:Int
        let sourceDigest:String
        let reference:UInt64
        init?(_ t:Track,_ index:Int) {
            guard t.events.indices.contains(index),t.retained.indices.contains(index),
                  t.report.dataSHA256.indices.contains(index),
                  t.retained[index].count==8*FullAnalogRecord.groups else {return nil}
            plan=t.witness.planID
            module=t.id
            segment=index
            sourceDigest=t.report.dataSHA256[index]
            reference=t.events[index].reference
        }
    }
    struct Compensation:Sendable {
        let key:SignalKey
        let view:BufferInterleave
        init(_ t:Track,segment:Int)throws {
            guard let key=SignalKey(t,segment) else {throw Witness.invalid}
            self.key=key
            view=try BufferInterleave(t.retained[segment])
        }
        var mode:ScopeFrame.BufferView? {ScopeFrame.BufferView(corrected:view.corrected)}
    }
    func frame(_ id:FleetBinding,segment:Int,page:Int,compensation:Compensation?=nil) throws -> ScopeFrame {
        guard let t=tracks.first(where:{$0.id==id}),(1...FullAnalogFile.pages).contains(page),
              t.events.indices.contains(segment) else {throw Witness.invalid}
        let start=(page-1)*FullAnalogFile.pageSize
        let n=min(FullAnalogFile.pageSize,FullAnalogRecord.groups-start)
        let data:[[Double]],first:Int
        if let c=compensation {
            guard c.key==SignalKey(t,segment),c.key.plan==plan.id else {throw Witness.invalid}
            let slice=try c.view.page(start..<(start+n))
            data=slice.codes
            first=slice.groups.lowerBound
        } else {
            data=try t.codes(segment:segment,start:start,count:n)
            first=start
        }
        let e=t.events[segment]
        let offset=2*(first-e.origin.before)
        let names=ScopeFrame.pairNames
        var details=["card":id.label,"physicalPort":String(id.port),"registryID":t.witness.front.table.registryID,
                     "acquisitionGroup":plan.id.uuidString,"commonStart":plan.source.map{"PXI_Trig0 "+$0.label} ?? "none",
                     "layout":"candidate01_23",
                     "encoding":"signed10","samplesPerGroup":"2","orderVerified":"false","timingMode":"nominal",
                     "referenceIndex":String(-offset),"referenceIndexMeaning":"firstSampleOfGroup",
                     "relativeDelayVerified":"false","hardwarePhaseVerified":"false","timebaseVerified":"false",
                     "physicalChannelsVerified":"false","calibrated":"false","voltageVerified":"false",
                     "referenceTick":String(e.reference),"tdcWord":String(e.tdcWord),
                     "dataSHA256":t.report.dataSHA256[segment]]
        if let c=compensation,let mode=c.mode {
            mode.describe(&details)
            details["sourceDataSHA256"]=details.removeValue(forKey:"dataSHA256")
            details["firMarginGroups"]=String(InterleaveDSP.radius)
            for i in c.view.corrected {
                guard let fit=c.view.channel(i)?.fit else {throw Witness.invalid}
                let label=names[i]
                details[label+"GainRatio"]=String(fit.pair.oddOverEven)
                details[label+"SkewPS"]=String(fit.pair.skewPS)
                details[label+"ValidationDB"]=String(fit.reductionDB)
                details[label+"Check"]=fit.frequencyHz==nil ? "midpoint":"carrier"
            }
        }
        return try ScopeFrame(channels:names,values:Dictionary(uniqueKeysWithValues:zip(names,data)),
            unit:"code",startS:Double(offset)*4e-10,intervalS:4e-10,source:"PXIe-5160 · "+id.label+" · "+plan.name,
            first:first*2,metadata:.init(format:compensation?.mode==nil ? "SD200 module buffer 1":"SD200 module interleave 1",
                origin:"SD200",record:segment+1,
                records:t.events.count,totalSamples:2*FullAnalogRecord.groups,details:details))
    }
}

extension FleetBuffer {
    struct Index:Codable,Equatable {
        struct Entry:Codable,Equatable {
            let file:String
            let source:Witness
            let report:FullAnalogAudit.Summary
        }
        static let type="PXIe-5160 buffer group 1"
        var format=type
        let plan:FleetPlan
        let boards:[Entry]
        var hardwarePhaseVerified=false
    }
    @discardableResult func export(_ folder:URL) throws -> Index {
        try SD200ArrayIO.publish(folder,suffix:"pxgroup",error:Witness.invalid) {root in
            let entries=try tracks.map {track -> Index.Entry in
                let path=root.appendingPathComponent(track.file)
                try SD200ArrayIO.write(path) {writer in
                    for page in track.pages {
                        try Task.checkCancellation()
                        try writer.write(contentsOf:page)
                    }
                }
                let read=try FullRecordInput(path)
                try read.hashRemaining()
                guard try read.finish().map({String(format:"%02x",$0)}).joined()==track.report.bodySHA256
                else {throw Witness.invalid}
                return Index.Entry(file:track.file,source:track.witness,report:track.report)
            }
            return Index(plan:plan,boards:entries)
        }
    }

    fileprivate static func load(_ url:URL,bytes:Data) throws -> Self {
        let index=try JSONDecoder().decode(Index.self,from:bytes)
        let plan=index.plan
        try plan.validate()
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.prettyPrinted,.sortedKeys,.withoutEscapingSlashes]
        guard let spec=plan.buffer,let depth=spec.depth,index.format==Index.type,
              !index.hardwarePhaseVerified,try encoder.encode(index)==bytes,
              (1...plan.members.count).contains(index.boards.count),
              index.boards.map(\.source.id)==plan.ordered.map(\.id).filter(Set(index.boards.map(\.source.id)).contains),
              index.boards.allSatisfy({$0.file==$0.source.id.label+".dma"}),
              Set(try FileManager.default.contentsOfDirectory(atPath:url.path))==Set(index.boards.map(\.file)+["index.json"])
        else {throw Witness.invalid}
        try StreamMemory.require(spec.bytes*index.boards.count)
        let joint=try plan.timing == .sharedStart ?
            FleetJoint.Evidence(plan,index.boards.map(\.source),replay:true):nil
        let tracks=try index.boards.map {entry -> Track in
            try Task.checkCancellation()
            let file=try FullRecordInput(url.appendingPathComponent(entry.file))
            guard file.count<=spec.bytes,entry.report.dataSHA256.count==depth.rawValue else {throw Witness.invalid}
            let t=try Track(plan:plan,witness:entry.source,replay:true,joint:joint,read:{_,n in
                try Task.checkCancellation()
                return try file.read(n)
            })
            guard entry.report==t.report,
                  try file.finish().map({String(format:"%02x",$0)}).joined()==t.report.bodySHA256
            else {throw Witness.invalid}
            return t
        }
        return try Self(plan:plan,tracks:tracks)
    }
}

/// One Finder document type and one history list, with distinct validators
/// for retained Live samples and full-rate, segmented board records.
enum FleetArchive:Sendable {
    case live(FleetRecording)
    case buffer(FleetBuffer)
    var plan:FleetPlan {
        switch self {case .live(let value):return value.plan;case .buffer(let value):return value.plan}
    }
    var bytes:UInt64 {
        switch self {
        case .live(let x):return x.tracks.reduce(0) {$0+UInt64($1.recording.receipt.retainedBytes)}
        case .buffer(let x):return x.tracks.reduce(0) {$0+UInt64($1.byteCount)}
        }
    }
    func export(_ url:URL) throws {
        switch self {case .live(let value):try value.export(url);case .buffer(let value):try value.export(url)}
    }
    static func open(_ folder:URL) throws -> Self {
        struct Tag:Decodable {let format:String}
        let root=folder.standardizedFileURL
        guard folder.isFileURL,root.pathExtension.lowercased()=="pxgroup",
              folder.path==root.path,root.resolvingSymlinksInPath().path==root.path else {throw FleetBuffer.Witness.invalid}
        let index=try FullRecordInput(root.appendingPathComponent("index.json"))
        guard index.count<=32<<20 else {throw FleetBuffer.Witness.invalid}
        var bytes=Data()
        while bytes.count<index.count {
            bytes.append(try index.read(min(index.count-bytes.count,FullAnalogAudit.size)))
        }
        _=try index.finish()
        let tag=try JSONDecoder().decode(Tag.self,from:bytes)
        if tag.format==FleetBuffer.Index.type {return .buffer(try FleetBuffer.load(root,bytes:bytes))}
        return .live(try SD200LiveRecording.openGroup(root))
    }
}
