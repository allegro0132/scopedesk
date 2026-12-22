import Foundation

@main struct PairedTests {
    static func main() throws {
        precondition(CommandLine.arguments.count==3 || CommandLine.arguments.count==4)
        let stream=URL(fileURLWithPath:CommandLine.arguments[2])
        let data=try Data(contentsOf:stream,options:.mappedIfSafe)
        let boot=8*PairedAnalogSource.bootWords
        let span=boot+FullAnalogAudit.pages*FullAnalogAudit.size+128
        let frontSize=144+PXIeAnalogBytes+CalibrationReport.bytes
        let start=2*frontSize
        precondition(data.count==start+2*span)
        func read(_ board:Int) throws -> PairedAnalogSource.Card {
            func words(_ x:Data) -> [UInt64] { FullAnalogAudit.words(x,0,x.count/8) }
            let raw=FullAnalogAudit.words(data,start+board*span,PairedAnalogSource.bootWords)
            let base=board*frontSize
            let selected=FullAnalogAudit.words(data,base,2)
            let front=data.subdata(in:(base+16)..<(base+frontSize))
            let name=board==0 ? "A":"B"
            let data=Data(front.suffix(CalibrationReport.bytes))
            let entry=UInt64(456+board)
            var meta:[UInt64] = [UInt64(PXIeStampAPI),entry,0,16384,UInt64(data.count),8,50000,7,63,23,0,0,0,0,0,0]
            for (i,range) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
                meta[i+10] = UInt64(data[range].reduce(UInt16(0),{ $0 &+ UInt16($1) }))*65537
            }
            let cal = try CalibrationReport(card:name,entry:entry,meta:meta) { n,bytes in
                let start=(n-PXIeCalibrationFirst)*bytes
                return words(data[start..<(start+bytes)])
            }
            guard let p=TomicProfile(cal,card:name,registryID:cal.registryID)?.forTest(
                Int(selected[0]),bandMHz:Int(selected[1])) else { fatalError() }
            let header=words(front.prefix(128))
            let a=try AnalogReport(test:.front,profile:p,meta:header,words:words(front[128..<(128+PXIeAnalogBytes)]))
            return .init(table:cal,front:a,trim:nil,words:raw)
        }
        let source=try PairedAnalogSource(source:"fixture",bindings:nil,a:read(0),b:read(1))
        let result=try source.check()
        precondition(result.sameSpacing && result.recordsB.allSatisfy({ $0.tdcWord==0 }))
        precondition(source.a.front.rangeMV==500 && source.a.front.bandMHz==300)
        precondition(source.b.front.rangeMV==100 && source.b.front.bandMHz==175)
        precondition(source.a.table.sha256 != source.b.table.sha256)
        print("Checked pair",result.recordsA[0].first,result.recordsB[0].first,result.deltaTicks)
        let path=stream.deletingLastPathComponent().appendingPathComponent("pair-test.pxjoint")
        let fm=FileManager.default
        func page(_ card:Int,_ sequence:Int) -> Data {
            let at=start+card*span+boot+(sequence-1)*FullAnalogAudit.size
            return data.subdata(in:at..<(at+FullAnalogAudit.size))
        }
        var rejected=0
        func reject(_ run:() throws -> Void) {
            do { try run();preconditionFailure("bad input accepted") }
            catch { rejected+=1 }
        }
        for i in [0,1] {
            let last=FullAnalogAudit.words(page(i,FullAnalogAudit.pages),0,16)
            let actual=FullAnalogAudit.words(data,start+(i+1)*span-128,16)
            let id=UInt64(456+i)
            let expected=try PairedAnalogTrial.commitReceipt(last,id:id)
            precondition(last[9]==1 && actual[9]==2 && actual==expected)
            reject { _=try PairedAnalogTrial.commitReceipt(actual,id:id) }
            reject { _=try PairedAnalogTrial.commitReceipt(last,id:id+1) }
            for slot in [0,1,2,4,5,6,9,13,14,15] {
                var bad=last
                bad[slot]=UInt64.max
                reject { _=try PairedAnalogTrial.commitReceipt(bad,id:id) }
            }
            let old=i==0 ? source.a:source.b
            let indices=[0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,16,21,28,31,32,48,49,
                         62,65,73,75,86,92,94,95,96,112,118,126,128,129,130,131,133,134,135,138,143]
            for idx in Set(indices+(i==1 ? Array(80..<96):[])) {
                var raw=old.words
                raw[idx]=UInt64.max
                let bad=PairedAnalogSource.Card(table:old.table,front:old.front,trim:old.trim,words:raw)
                let changed=PairedAnalogSource(source:"fixture",bindings:nil,a:i==0 ? bad:source.a,b:i==1 ? bad:source.b)
                reject { _=try changed.check(replay:true) }
            }
        }
        reject { _=try PairedAnalogSource(source:"directDMA",bindings:nil,a:source.a,b:source.b).check() }
        reject { _=try PairedAnalogSource(source:"fixture",bindings:nil,a:source.b,b:source.a).check() }
        var seals=[Int]()
        reject {
            _=try PairedAnalogFile.write(to:path,source:source,read:{ _,_ in page(1,1) },commit:{_ in preconditionFailure()})
        }
        precondition(!fm.fileExists(atPath:path.path))
        reject {
            _=try PairedAnalogFile.write(to:path,source:source,read:page,commit:{ i in
                if i==1 { throw PairedAnalogSource.invalid }
                seals.append(i)
            })
        }
        precondition(seals==[0] && !fm.fileExists(atPath:path.path))
        seals=[]
        let reports=try PairedAnalogFile.write(to:path,source:source,read:page,commit:{ seals.append($0) })
        defer { try? fm.removeItem(at:path) }
        let file=try PairedAnalogFile.open(path)
        guard let b=file.listenerLevels else {throw CenteredLevels.invalid}
        precondition(b.card=="B" && b.origin=="fixture" && b.registryID==source.b.table.registryID &&
                     b.tableSHA256==source.b.table.sha256 && b.version==source.b.table.version &&
                     b.rangeMV==100 && b.bandMHz==175 && b.slots.count==2 &&
                     !b.physicalChannelsVerified && !b.voltageVerified && !b.timebaseVerified &&
                     b.comparator==nil && b.searchRadius==0)
        for i in 0...1 {
            let record=result.recordsB[i],slot=b.slots[i]
            precondition(slot.record==i+1 && slot.firstGroup==record.first &&
                         slot.referenceTicks==String(record.reference) &&
                         slot.referenceGroup==record.first+PXIeDepthPre &&
                         slot.dataSHA256==reports[1].dataSHA256[i] && slot.lanes.count==4 &&
                         slot.lanes.allSatisfy({$0.crossings==nil && $0.closestCrossingGroups==nil}))
            let raw=try file.page(1,slot:i)
            let columns=Array(raw.columns.suffix(4))
            let page=try b.estimatedPage(columns,slot:i,digest:slot.dataSHA256)
            precondition(page.count==4 && page[0].first==b.scales[0].mv(Int(columns[0][0])))
            reject { _=try b.estimatedPage(columns,slot:i,digest:reports[0].dataSHA256[i]) }
            reject { _=try b.estimatedPage(raw.columns,slot:i,digest:slot.dataSHA256) }
        }
        precondition(seals==[0,1] && file.header.summaries==reports && reports.count==2)
        precondition(reports[0].triggerChoice==52 && result.source?.trigger==FullTriggerChoice(input:1,rising:false,levelMV:20) && reports[1].triggerChoice==nil)
        for slot in 0...1 {
            for n in [1,FullAnalogFile.referencePage,22] {
                let p=try file.page(n,slot:slot)
                precondition(p.columns.count==8 && p.first==(n-1)*FullAnalogFile.pageSize)
                precondition(p.columns[7].allSatisfy({abs($0)<=6}))
                precondition(p.columns[0].allSatisfy({abs($0)<=6}))
                if n==1 {precondition(p.columns[2][0] > 100)}
                if n==22 {precondition(p.columns[2].last! < -100)}
            }
        }
        reject { _=try file.page(1,slot:2) }
        reject { _=try file.page(0,slot:1) }
        reject { _=try PairedAnalogFile.write(to:path,source:source,read:page,commit:{_ in preconditionFailure()}) }
        if CommandLine.arguments.count==4 {
            try fm.copyItem(at:path,to:URL(fileURLWithPath:CommandLine.arguments[3]))
        }
        let raw=try FileHandle(forWritingTo:path)
        try raw.seek(toOffset:UInt64(PairedAnalogFile.headerSize+PairedAnalogFile.cardSize+129))
        try raw.write(contentsOf:Data([0xff]))
        try raw.close()
        reject { _=try file.page(2,slot:1) }
        reject { _=try PairedAnalogFile.open(path) }
        print("Paired acquisition: 212 DMA pages, eight columns and",rejected,"failures rejected")
    }
}
