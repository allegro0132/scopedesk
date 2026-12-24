import Foundation
import CryptoKit

@main enum PassiveTest {
    static func main() throws {
        let directory=URL(fileURLWithPath:CommandLine.arguments[1])
        let output=directory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:output,withIntermediateDirectories:false)
        var total=0,failed=0,pages=0,settings=0
        do {
            let bytes=try Data(contentsOf:directory.appendingPathComponent("choices.bin"))
            var cursor=0
            func take(_ n:Int) -> [UInt64] {
                defer {cursor+=8*n}
                return FullAnalogAudit.words(bytes,cursor,n)
            }
            let table=try CalibrationReport(card:"A",entry:456,meta:take(16)) { _,n in take(n/8) }
            let base=TomicProfile(table,card:"A",registryID:table.registryID)!
            for mv in TomicProfile.testRanges {
                let front=try AnalogReport(test:.front,profile:base.forTest(mv)!,
                                           meta:take(16),words:take(PXIeAnalogBytes/8))
                for choice in SenseChoice.choices(rangeMV:mv) {
                    let source=PassiveSource(source:"fixture",table:table,front:front,receipt:take(64))
                    let a=try source.audit(replay:true)
                    precondition(a.records.count==2 && source.choice==choice)
                    settings+=1
                }
            }
            precondition(settings==2056 && bytes.count==cursor)
        }
        for card in ["A","B"] {
            let data=try Data(contentsOf:directory.appendingPathComponent(card+".bin"))
            var cursor=0
            func words(_ n:Int) -> [UInt64] {
                defer {cursor+=8*n}
                return FullAnalogAudit.words(data,cursor,n)
            }
            let id:UInt64=card=="A" ? 456:457
            let table=try CalibrationReport(card:card,entry:id,meta:words(16)) { _,n in words(n/8) }
            let base=TomicProfile(table,card:card,registryID:table.registryID)!
            let front=try AnalogReport(test:.front,profile:base.forTest(10000)!,
                                       meta:words(16),words:words(PXIeAnalogBytes/8))
            let v=words(64)
            let source=PassiveSource(source:"fixture",table:table,front:front,receipt:v)
            let url=output.appendingPathComponent(card+".pxpassive")
            precondition(data.count==cursor+FullAnalogAudit.size*FullAnalogAudit.pages)
            let model=try source.audit(replay:false)
            precondition(model.records.count==2 && model.accepted==0)
            func reject(_ tryIt:() throws ->Void) {
                do { try tryIt();preconditionFailure("accepted alteration \(failed)") }
                catch {failed+=1}
            }
            let alternate=PassiveSource(source:"directDMA",table:table,front:front,receipt:v)
            reject { _=try alternate.audit(replay:true) }
            var live=v
            live[16+PXIeLinkStreams] &= ~UInt64(0x40000)
            func checkLive(_ words:[UInt64]) throws {
                _=try PassiveSource(source:"directDMA",table:table,front:front,receipt:words)
                    .checked(replay:true,liveInput:true)
            }
            reject { try checkLive(live) }
            live[13]=(live[13] & 0xffff_ffff_0000_0000) | 0x3c076
            try checkLive(live)
            live[16+PXIeLinkStreams] |= 1
            reject { try checkLive(live) }
            for i in 0..<64 {
                var corrupted=v
                corrupted[i]=UInt64.max
                reject { _=try PassiveSource(source:"fixture",table:table,front:front,receipt:corrupted).audit(replay:true) }
            }
            var committed=false,received=0
            func read(_ n:Int) -> Data {
                let p=cursor+(n-1)*FullAnalogAudit.size
                return data.subdata(in:p..<(p+FullAnalogAudit.size))
            }
            for (n,byte) in [(1,0),(1,8),(1,12*8),(1,13*8),(1,128+320),(2,128+320+1),
                             (54,128+40),(106,FullAnalogAudit.size-1)] {
                reject {
                    _=try PassiveFile.write(to:url,source:source,read:{ i in
                        var x=read(i)
                        if i==n { x[byte]^=1 }
                        return x
                    },commit:{committed=true})
                }
                precondition(!committed && !FileManager.default.fileExists(atPath:url.path))
            }
            let summary=try PassiveFile.write(to:url,source:source,read:{ n in
                received+=1
                precondition(n==received && !committed)
                return read(n)
            },commit:{precondition(received==106 && !committed);committed=true})
            precondition(committed && summary.deltas.isEmpty && summary.anchors==2 &&
                         summary.seams==1374 && summary.retainedBytes==42238976 &&
                         summary.splitWindows==(card=="A" ? 2:0) && summary.physicalReads==1378+summary.splitWindows)
            reject { _=try FullAnalogFile.open(url) }
            reject { _=try PassiveFile.write(to:url,source:source,read:{_ in fatalError()},commit:{fatalError()}) }
            let file=try PassiveFile.open(url)
            precondition(file.source.card==card && file.source.source=="fixture" && file.report==summary)
            precondition(file.edges.allSatisfy({ $0==nil }) && file.source.choice==SenseChoice.standard(card,rangeMV:10000))
            reject { _=try file.page(0,slot:0) }
            reject { _=try file.page(1,slot:2) }
            for slot in 0...1 {
                var index=0
                for n in 1...PassiveFile.pages {
                    let page=try file.page(n,slot:slot)
                    precondition(page.first==index && page.columns.count==4)
                    for j in 0..<page.columns[0].count {
                        let t=(index+1_250_000*2-PXIeDepthPre)%1_250_000
                        let high=(t<625000)==(card=="A")
                        for lane in 0..<4 {
                            let on=lane/2==(card=="A" ? 0:1)
                            let code=(on ? (high ? 338:0) : 7*lane-32)+(17*t+5*lane+9*slot)%13-6
                            precondition(Int(page.columns[lane][j])==code)
                        }
                        total+=4
                        index+=1
                    }
                    pages+=1
                }
                precondition(index==FullAnalogRecord.groups)
            }
            let handle=try FileHandle(forWritingTo:url)
            try handle.seek(toOffset:16)
            let original=try Data(contentsOf:url).subdata(in:16..<17)
            try handle.write(contentsOf:Data([original[0]^1]))
            reject { _=try file.page(1,slot:0) }
            reject { _=try PassiveFile.open(url) }
            try handle.seek(toOffset:16)
            try handle.write(contentsOf:original)
            try handle.close()
            _=try PassiveFile.open(url)
        }
        print("Passive capture: \(settings) calibrated comparator settings, \(pages) pages, \(total) exact codes, \(failed) rejected inputs")
        print(output.path)
    }
}
