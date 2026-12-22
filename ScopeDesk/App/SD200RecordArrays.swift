import Foundation
import CryptoKit

/// One complete NPY cube per card, indexed by [record, sample, input].
/// An ADC pair contributes two consecutive samples per group. This order
/// differs from the decimated streams. Never concatenate across triggers.
struct SD200RecordArrays: Encodable, Equatable {
    struct Card: Encodable, Equatable {
        let card, registryID, file, tableSHA256, arraySHA256: String
        let probeVersion, fileBytes: Int
        let shape: [Int]
        // Offset steps do not have one conversion valid for the whole record.
        let scales: [CenteredLevels.Scale]?
        let comparator: CenteredLevels.Comparator?
    }

    struct Trigger: Encodable, Equatable {
        let kind, card: String
        let input: Int?
        let rising: Bool?
        let requestedMV: Double?
        let receiverRoute: String?
    }

    let format="SD200N01", dtype="<i2", unit="code", layout="candidate01_23"
    let axes=["record","sample","input"], columns=[[0,1],[2,3]]
    let nominalSamplePS=400
    let sampleOrderVerified=false, physicalChannelsVerified=false, voltageVerified=false
    let phaseVerified=false, calibrated=false, independentOrigins=true
    let provenance: FullRecordProvenance
    let trigger: Trigger
    let windows: SD200SavedWindows
    let triggersSHA256: String
    let cards: [Card]

    static func arrayBytes(_ depth:Int) -> Int? {
        guard [1,2,4,8,16].contains(depth) else {return nil}
        return 128 + 8*FullAnalogRecord.groups*depth
    }

    private struct Plan {
        let tables:[CalibrationReport]
        let levels:[CenteredLevels]?
        let trigger:Trigger

        init(_ item:SD200Recording) throws {
            var scales=item.fixedLevels.map {[$0]}
            var kind="local"
            var edge:(input:Int,rising:Bool,levelMV:Double)?
            switch item {
            case .joint(let f,_):
                tables=[f.header.source.a.table,f.header.source.b.table]
                scales=f.pairedLevels
                kind=f.header.source.fixedInput ? "analogInputEdge":"internalAnalogStep"
                edge=f.checks.trigger
            case .input(let f,_):
                tables=[f.source.table]
                guard let c=f.source.choice else {throw SD200Recording.invalid}
                kind="analogInputEdge"
                edge=(c.input,c.rising,c.levelMV)
            case .passive(let f,_):
                tables=[f.source.table]
                guard let c=f.source.choice else {throw SD200Recording.invalid}
                kind="analogInputEdge"
                edge=(c.input,c.rising,c.levelMV)
            case .manual(let f,_): tables=[f.source.table]
            case .returnStep(let f,_):
                tables=[f.source.local.table]
                kind="localWithOffsetStep"
            case .fast(let f,_):
                tables=[f.source.table]
                kind="internalAnalogStep"
                let c=f.source.trigger
                edge=(c.input,c.rising,Double(c.levelMV))
            case .burst(let f,_):
                tables=[f.source.table]
                kind="internalAnalogStep"
                let c=f.source.trigger
                edge=(c.input,c.rising,Double(c.levelMV))
            default: throw SD200Recording.invalid
            }
            guard edge != nil || (kind=="local" || kind=="localWithOffsetStep"),
                  scales==nil || scales?.count==tables.count,
                  (kind=="analogInputEdge" || kind=="local")==(scales != nil)
            else {throw SD200Recording.invalid}
            levels=scales
            trigger=Trigger(kind:kind,card:tables[0].card,input:edge?.input,rising:edge?.rising,
                            requestedMV:edge?.levelMV,receiverRoute:tables.count==2 ? "PXI_Trig0":nil)
        }
    }

    private final class Sink {
        let writer:FileHandle
        var hash=SHA256()
        var bytes=0

        init(_ file:FileHandle,_ shape:[Int]) throws {
            writer=file
            try append(SD200ArrayIO.header(shape))
        }

        private func append(_ data:Data) throws {
            try writer.write(contentsOf:data)
            hash.update(data:data)
            bytes+=data.count
        }

        func append(_ values:[[Int16]], base:Int, count:Int) throws {
            var data=Data(count:8*count)
            try data.withUnsafeMutableBytes { (p:UnsafeMutableRawBufferPointer) in
                // NPY row-major pairs (L0,L2), then (L1,L3). Keep the
                // signed 10-bit codes. Do not apply offsets or remove DC.
                for lane in 0..<4 {
                    let column=values[base+lane]
                    let laneOffset=[0,4,2,6][lane]
                    for i in column.indices {
                        let v=column[i]
                        guard (-512...511).contains(v) else {throw SD200Recording.invalid}
                        p.storeBytes(of:v.littleEndian,toByteOffset:8*i+laneOffset,as:Int16.self)
                    }
                }
            }
            try append(data)
        }

        func finish(_ shape:[Int], _ table:CalibrationReport, _ levels:CenteredLevels?) throws -> Card {
            guard let h=table.sha256,h.count==64,let size=arrayBytes(shape[0]),bytes==size,
                  try writer.offset()==UInt64(size) else {throw SD200Recording.invalid}
            if let l=levels {
                guard l.tableSHA256==h,l.card==table.card,l.registryID==table.registryID,
                      l.version==table.version,l.groupsPerSlot==FullAnalogRecord.groups,
                      l.slots.count==shape[0],l.scales.map(\.input)==[0,1],
                      l.scales.map(\.columns)==[[0,1],[2,3]],
                      l.scales.allSatisfy({ $0.mvPerCode.isFinite && $0.mvPerCode>0 && $0.zeroMV.isFinite })
                else {throw SD200Recording.invalid}
            }
            let hex=hash.finalize().map {String(format:"%02x",$0)}.joined()
            return Card(card:table.card,registryID:table.registryID,file:table.card+".npy",
                        tableSHA256:h,arraySHA256:hex,probeVersion:table.version,fileBytes:size,
                        shape:shape,scales:levels?.scales,comparator:levels?.comparator)
        }
    }

    // The source readers hash the complete physical file around this loop.
    // An error prevents publication of both members, including a finished A.
    private static func transfer(_ item:SD200Recording, count:Int, to sinks:[Sink]) throws {
        func pages(_ read:(Int,Int)throws->(first:Int,columns:[[Int16]])) throws {
            for record in 0..<count {
                var position=0
                for number in 1...FullAnalogFile.pages {
                    try Task.checkCancellation()
                    try autoreleasepool {
                        let page=try read(number,record)
                        let n=min(FullAnalogFile.pageSize,FullAnalogRecord.groups-position)
                        guard n>0,page.first==position,page.columns.count==4*sinks.count,
                              page.columns.allSatisfy({$0.count==n}) else {throw SD200Recording.invalid}
                        for (i,sink) in sinks.enumerated() {
                            try sink.append(page.columns,base:4*i,count:n)
                        }
                        position+=n
                    }
                }
                guard position==FullAnalogRecord.groups else {throw SD200Recording.invalid}
            }
        }
        switch item {
        case .manual(let f,_): try f.withVerifiedPages(pages)
        case .input(let f,_): try f.withVerifiedPages(pages)
        case .passive(let f,_): try f.withVerifiedPages(pages)
        case .returnStep(let f,_): try f.withVerifiedPages(pages)
        case .fast(let f,_): try f.withVerifiedPages(pages)
        case .burst(let f,_): try f.withVerifiedPages(pages)
        case .joint(let f,_):
            try f.withVerifiedPages { read in
                try pages { number,slot in
                    let page=try read(number,slot)
                    return (page.first,page.columns)
                }
            }
        default: throw SD200Recording.invalid
        }
    }

    static func export(_ item:SD200Recording, to url:URL, fixture:Bool=false) throws -> Self {
        let plan=try Plan(item)
        guard let list=SD200TriggerList(item),let timeline=SD200SavedWindows(item),
              let provenance=item.provenance,provenance.encodedOrigin==(fixture ? "fixture":"directDMA"),
              plan.tables.map(\.card)==provenance.cards,plan.tables.map(\.registryID)==provenance.registryIDs,
              timeline.cards.map(\.card)==provenance.cards,provenance.displayOrigin==timeline.source,
              list.fileSHA256==timeline.fileSHA256,let depth=timeline.cards.first?.records.count,
              arrayBytes(depth) != nil,timeline.cards.allSatisfy({$0.records.map(\.section)==list.sections}),
              plan.tables.count==(list.paired ? 2:1)
        else {throw SD200Recording.invalid}
        let shape=[depth,2*FullAnalogRecord.groups,2]
        let error=ScopeError(L("Choose a writable folder and a new .pxsegments name. Existing files are kept."))
        return try SD200ArrayIO.publish(url,suffix:"pxsegments",error:error) { stage in
            var cards=[Card]()
            func write(_ sinks:[Sink]) throws {
                let i=sinks.count
                if i<plan.tables.count {
                    try SD200ArrayIO.write(stage.appendingPathComponent(plan.tables[i].card+".npy")) { file in
                        try write(sinks+[try Sink(file,shape)])
                    }
                    return
                }
                try transfer(item,count:depth,to:sinks)
                for (j,sink) in sinks.enumerated() {
                    cards.append(try sink.finish(shape,plan.tables[j],plan.levels?[j]))
                }
            }
            try write([])
            let csv=Data(list.csv().utf8)
            try SD200ArrayIO.write(stage.appendingPathComponent("triggers.csv")) {try $0.write(contentsOf:csv)}
            return Self(provenance:provenance,trigger:plan.trigger,windows:timeline,
                        triggersSHA256:CalibrationReport.digest(csv),cards:cards)
        }
    }
}
