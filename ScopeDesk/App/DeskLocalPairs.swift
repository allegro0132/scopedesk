import Foundation

/// Header views of past recordings. Nothing read here becomes an
/// observation, a configuration request or a permission to acquire.
struct DeskLocalPair:Identifiable {
    struct Segment {
        let url:URL
        let file:FullRecordInput.Identity
        let version,count,input:Int
        let rising:Bool
        let level:Double
        let internalSteps:Bool
        let entry:DeskJointHistory.Entry?
        let recorded:DeskRecordedInputs?
        var modified:Date {Date(timeIntervalSince1970:Double(file.seconds))}
        var number:Int {entry?.id ?? 1}

        init?(_ folder:URL,in root:URL) {
            guard let (header,file,url)=DeskJointSession.readHeader(folder,in:root) else {return nil}
            let pair=header.source
            guard pair.source=="directDMA",pair.bindings?.count==2,
                  [2,4,8,16].contains(pair.slots),
                  file.size==PairedAnalogFile.headerSize+pair.slots*PairedAnalogFile.cardSize,
                  let checked=try? pair.check(replay:true),let edge=checked.trigger,
                  (0...1).contains(edge.input),edge.levelMV.isFinite,
                  checked.recordsA.count==pair.slots,checked.recordsB.count==pair.slots,
                  let passes=try? JointSeriesPass.metadata(pair,checked) else {return nil}
            if passes.isEmpty {entry=nil}
            else {
                guard let value=try? DeskJointHistory.Entry(url,identity:file,header:header,checks:checked)
                else {return nil}
                entry=value
            }
            self.url=url
            self.file=file
            recorded=DeskRecordedInputs(pair)
            version=pair.a.table.version
            count=pair.slots
            input=edge.input
            rising=edge.rising
            level=edge.levelMV
            internalSteps = !pair.fixedInput
        }
    }

    enum Kind {
        case stream(DeskDuoHistory)
        case segments([Segment])
    }
    let id:URL
    let date:Date
    let version:Int
    let kind:Kind
    var streaming:Bool {if case .stream=kind {return true};return false}
    var shortName:String {String(id.deletingLastPathComponent().lastPathComponent.prefix(8))}
    var count:Int {
        switch kind {
        case .stream(let history):return history.entries.count
        case .segments(let rows):return rows.count
        }
    }

    static func library(_ root:URL)->[Self] {
        let folders=DeskStreamSession.recent(in:root)
        var result=[Self]()
        for history in DeskDuoHistory.local(in:root,folders:folders) {
            guard let last=history.entries.last else {continue}
            result.append(Self(id:last.url,date:last.modified,version:last.match.version,kind:.stream(history)))
        }
        var grouped=[[String]:[Segment]]()
        func add(_ rows:[Segment]) {
            guard let last=rows.last else {return}
            result.append(Self(id:last.url,date:last.modified,version:last.version,kind:.segments(rows)))
        }
        for folder in folders {
            if Task.isCancelled {return []}
            guard let row=autoreleasepool(invoking:{ Segment(folder,in:root) }) else {continue}
            if let key=row.entry?.header.source.bindings {
                grouped[key,default:[]].append(row)
            } else {add([row])}
        }
        for rows in grouped.values {
            guard Set(rows.map(\.number)).count==rows.count else {continue}
            if (try? DeskJointHistory(rows.compactMap(\.entry))) != nil {
                add(rows.sorted{$0.number<$1.number})
            } else {
                // A gap or incompatible settings do not authorize linking.
                for row in rows {add([row])}
            }
        }
        return result.sorted {
            $0.date==$1.date ? $0.id.path<$1.id.path:$0.date>$1.date
        }
    }

    struct Selection {
        fileprivate let source:DeskLocalPair
        let url:URL
        let number:Int
        let card:String?
        let page:Int?
        let slot:Int?

        func open(in root:URL) throws ->(SD200Recording,DeskJointHistory?,DeskDuoHistory?) {
            let folder=url.deletingLastPathComponent()
            guard folder.deletingLastPathComponent().path==root.path else {throw SD200Recording.invalid}
            switch source.kind {
            case .stream(let history):
                guard let card,let page,slot==nil,let row=history.entries.first(where:{$0.url==url}),
                      row.match.round==number,(1...row.pages).contains(page) else {throw DeskDuoHistory.mismatch}
                return (try history.select(number,section:card),nil,history)
            case .segments(let rows):
                guard let slot,card==nil,page==nil,let selected=rows.first(where:{$0.url==url}),
                      selected.number==number,(0..<selected.count).contains(slot) else {throw DeskJointHistory.mismatch}
                try checkSegments(rows,root)
                let item:SD200Recording
                var groups:DeskJointHistory?
                if rows.count>1 {
                    var history=try DeskJointHistory(rows.compactMap(\.entry))
                    item=try history.localSelection(url,slot:slot)
                    groups=history
                } else {
                    let file=try PairedAnalogFile.open(url)
                    guard file.hasIdentity(selected.file) else {throw DeskJointHistory.changed}
                    item = .joint(file,slot)
                }
                try checkSegments(rows,root)
                return (item,groups,nil)
            }
        }

        private func checkSegments(_ rows:[Segment],_ root:URL) throws {
            for row in rows {
                try Task.checkCancellation()
                guard let (_,identity,path)=DeskJointSession.readHeader(row.url.deletingLastPathComponent(),in:root),
                      identity==row.file,path==row.url else {throw DeskJointHistory.changed}
            }
        }
    }

    func stream(_ round:Int,card:String,page:Int)->Selection? {
        guard case .stream(let history)=kind,["A","B"].contains(card),
              let row=history.entries.first(where:{$0.match.round==round}),
              (1...row.pages).contains(page) else {return nil}
        return Selection(source:self,url:row.url,number:round,card:card,page:page,slot:nil)
    }

    func segment(_ group:Int,slot:Int)->Selection? {
        guard case .segments(let rows)=kind,let row=rows.first(where:{$0.number==group}),
              (0..<row.count).contains(slot) else {return nil}
        return Selection(source:self,url:row.url,number:group,card:nil,page:nil,slot:slot)
    }
}
