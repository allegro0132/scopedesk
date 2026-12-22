import Foundation
import CryptoKit

private let batchBytes=16*31296
private func reject<T>(_ f:()throws->T) {
    do { _=try f(); fatalError("malformed depth data accepted") }
    catch {}
}

@main
struct DepthTests {
    static func main() throws {
        let paths=CommandLine.arguments.dropFirst().map{URL(fileURLWithPath:$0)}
        let f=try FileHandle(forReadingFrom:paths[0])
        let dir=paths[2]
        defer {try? f.close()}
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        func get(_ n:Int)throws->Data {
            guard let d=try f.read(upToCount:n),d.count==n else {throw ScopeError("fixture missing")}
            return d
        }
        func vector()throws->[UInt64] {
            let data=try get(128)
            return data.withUnsafeBytes { (b:UnsafeRawBufferPointer) in
                (0..<16).map{b.loadUnaligned(fromByteOffset:$0*8,as:UInt64.self)}
            }
        }
        var words=0,files=0
        for label in DepthSource.labels {
            let source=try DepthSource.load(paths[1],label:label)
            let marker=try get(16640)
            precondition(source.anchor==marker && source.referenceGroup-source.firstGroup==1280000)
            let writer=try DepthWriter(folder:dir,source:source)
            reject{try DepthWriter(folder:dir,source:source)}
            reject{try writer.audit.verify([])}
            reject{try writer.audit.report("fixture")}
            var last=[UInt64]()
            for i in 0..<43 {
                let summary=try vector(),data=try get(batchBytes)
                if i==0 && files==0 {
                    for start in [0,4,8,16,28,32,48,52,56,64,192,320,31296+320] {
                        var bad=data,test=DepthAudit(source)
                        bad[start]^=1
                        reject{try test.accept(bad)}
                    }
                    var test=DepthAudit(source)
                    reject{try test.accept(data.dropLast(1))}
                    reject{try test.accept(data+Data([0]))}
                }
                try writer.append(data,summary:summary)
                reject{try writer.audit.verify(summary,committed:true)}
                if i==0 {
                    for j in summary.indices {
                        var bad=summary
                        bad[j]^=1
                        reject{try writer.audit.verify(bad)}
                    }
                    var test=writer.audit
                    reject{try test.accept(data)}
                }
                last=summary
            }
            precondition(last[3]==688 && last[9]==687 && last[10]==1)
            let file=try writer.finish(origin:"fixture") {r in
                precondition(r.record==source.slot+1 && r.groups==2639936 && r.dmaBytes==21311488)
                precondition(!r.timebaseVerified && !r.physicalChannelsVerified && !r.skewCalibrated)
            }
            let receipt=try vector()
            try writer.audit.verify(receipt,committed:true)
            reject{try writer.audit.verify(receipt)}
            reject{try writer.finish(origin:"fixture"){_ in}}
            reject{try DepthWriter(folder:dir,source:source)}
            reject{try file.page(0)}
            reject{try file.page(Int.max)}
            precondition(file.referencePage==11 && file.pages==22)
            var total=0
            for number in 1...file.pages {
                let page=try file.page(number)
                precondition(page.firstGroup==source.firstGroup+total && page.columns.count==4)
                let n=page.columns[0].count
                if number==file.referencePage {precondition(page.referenceIndex==80000)}
                for k in 0..<n {
                    for j in 0..<4 {
                        let p=page.firstGroup+k-source.anchorSeek/8
                        let raw=(p*13+j*17+source.slot*31+(source.card=="A" ? 0:41))&1023
                        let actual=page.columns[j][k]
                        precondition(Int(actual)==(raw>=512 ? raw-1024:raw))
                        words+=1
                    }
                }
                total+=n
            }
            precondition(total==2639936 && file.samples.count==21119488)
            if files==0 {
                let target=dir.appendingPathComponent("temporary.raw")
                try file.exportRaw(target)
                reject{try file.exportRaw(target)}
                let raw=try Data(contentsOf:target)
                precondition(raw==file.samples)
                try FileManager.default.removeItem(at:target)
                let test=dir.appendingPathComponent("altered.pxdepth")
                let original=try Data(contentsOf:file.url)
                for pos in [0,8,16,24,65,3000,131071,131072,131072+320,original.count-1] {
                    var bad=original;bad[pos]^=1
                    try bad.write(to:test)
                    reject{try DepthFile.open(test)}
                }
                try original.dropLast(1).write(to:test)
                reject{try DepthFile.open(test)}
                try (original+Data([1])).write(to:test)
                reject{try DepthFile.open(test)}
                try FileManager.default.removeItem(at:test)
            }
            files+=1
        }
        for n in 1...2 {
            let b=try DepthFile.open(dir.appendingPathComponent("B\(n).pxdepth"))
            let a=try b.counterpart()
            let other=try DepthFile.open(dir.appendingPathComponent("B\(3-n).pxdepth"))
            precondition(a.report.card=="A" && a.report.record==n)
            reject{try a.page(1,peer:other)}
            reject{try b.page(1,peer:b)}
            for i in [1,a.referencePage,a.pages] {
                let pair=try b.page(i,peer:a)
                let play=Playback.depth(pair)
                let end=i==a.pages ? 119936:120000
                let delta=(i-1)*120000-1280000
                if let focus=pair.referenceFocus {
                    let count=Int(ceil(Double(end)/focus.zoom))
                    precondition(i==a.referencePage && count==2048)
                    precondition(Int(Double(end-count)*focus.pan)==pair.referenceIndex-1024)
                } else {precondition(i != a.referencePage)}
                precondition(pair.label=="AB\(n)" && pair.columns.count==8 && play.codeTraces.count==8)
                precondition(pair.referenceIndex == -delta && pair.firstGroup==a.report.referenceGroup+delta)
                precondition(pair.peerGroup==b.report.referenceGroup+delta && pair.columns[0].count==end)
                precondition(play.suggestedName.contains("AB\(n)") && play.title.contains("AB\(n)"))
                for j in [0,end-1] {
                    for lane in 0..<8 {
                        let src=(lane<4 ? a:b).samples
                        let idx=((i-1)*120000+j)*8+(lane%4)*2
                        let expected=Int16(bitPattern:UInt16(src[idx])|UInt16(src[idx+1])<<8)>>6
                        precondition(pair.columns[lane][j]==expected)
                    }
                }
            }
        }
        let eof=try f.read(upToCount:1)
        precondition(eof?.isEmpty != false && words==42238976 && files==4)
        print("Depth replay: \(words) signed codes, \(files) complete slots, 88 pages, status and byte-level rejection passed")
    }
}
