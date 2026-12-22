import AppKit
import SwiftUI
import CryptoKit

/// Exercise the same observer as the native host, using local captures only.
@main @MainActor struct SD200FullPreviewPlot {
    static let invalid=FullAnalogSource.invalid
    enum Inject:Error { case interrupted, commit }

    /// Only used to replay old sessions into the file writer. A simulated
    /// commit always throws. No hardware or new recording is produced.
    struct Saved<S:FullCaptureSource>:FullCaptureSource {
        let source:S
        var provenance:FullRecordProvenance { source.provenance }
        static var fileMarker:String { S.fileMarker }
        func audit(replay:Bool) throws -> FullAnalogAudit { try source.audit(replay:true) }
        func edgePreview(_ retained:Data)->FullEdgeReadout? { nil }
    }

    static func check(_ envelope:FullReadMonitor.Envelope,raw:Data,first:Int,length:Int) throws {
        // Independent scalar decoding checks signedness, alignment and every
        // min/max. Boundaries are recomputed independently of the monitor.
        let n=envelope.bins.count
        guard n==256,envelope.firstGroup==first,envelope.count==length,
              first>=0, first+length<=raw.count/8 else { throw invalid }
        try raw.withUnsafeBytes { (bytes:UnsafeRawBufferPointer) in
            for (index,bin) in envelope.bins.enumerated() {
                let a=first+length*index/n
                let b=first+length*(index+1)/n
                guard a==envelope.start(index),b==envelope.start(index+1) else {throw invalid}
                for lane in 0..<4 {
                    var low=512,high = -513
                    for j in a..<b {
                        let k=8*j+lane*2
                        let code=Int(Int8(bitPattern:bytes[k+1]))*4 + Int(bytes[k]>>6)
                        low=min(low,code)
                        high=max(high,code)
                    }
                    guard low==bin.low[lane],high==bin.high[lane] else { throw invalid }
                }
            }
        }
    }

    static func render(_ sample:FullReadMonitor.Snapshot,_ folder:URL,_ name:String) throws {
        for lang:ScopeLanguage in [.simplifiedChinese,.english] {
            ScopeStrings.shared.language=lang
            for mode in SD200FullView.allCases {
                let detail=mode != .record
                let tag=mode == .samples ? "samples":detail ? "detail":"overview"
                let key=name+"-"+tag+"-"+lang.rawValue+".png"
                let view=SD200FullSnapshot(sample:sample,mode:.constant(mode),fit:.constant(detail))
                    .frame(width:242).padding(14).background(DeskColor.panel).environment(\.colorScheme,.dark)
                let renderer=ImageRenderer(content:view)
                renderer.scale=2
                guard let cg=renderer.cgImage,cg.width==540,cg.height>360,
                      let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]),
                      png.count>6500 else {throw invalid}
                try png.write(to:folder.appendingPathComponent(key),options:.withoutOverwriting)
                let large=SD200FullSnapshot(sample:sample,mode:.constant(mode),fit:.constant(detail),expanded:true)
                    .frame(width:1020).padding(20).background(DeskColor.panel).environment(\.colorScheme,.dark)
                let wide=ImageRenderer(content:large)
                wide.scale=2
                guard let image=wide.cgImage,image.width==2120,image.height>800,
                      let rendered=NSBitmapImageRep(cgImage:image).representation(using:.png,properties:[:]),
                      rendered.count>12000 else {throw invalid}
                try rendered.write(to:folder.appendingPathComponent("wide-"+key),options:.withoutOverwriting)
            }
        }
    }

    static func verify<S:FullCaptureSource>(_ type:S.Type,_ url:URL,_ folder:URL,
        _ show:Bool,_ identity:(S)->(String,String)) throws {
        let input=try FullRecordInput(url)
        let header=try FullCaptureFile<S>.Header.decode(input.read(65536))
        var audit=try header.source.audit(replay:true)
        let (card,id)=identity(header.source)
        guard let entry=UInt64(id.dropFirst(2),radix:16),
              let depth=InputDepth(rawValue:audit.records.count),
              input.count==65536+depth.pages*FullAnalogAudit.size,
              FullReadMonitor(card:"C",entry:entry,depth:depth)==nil,
              FullReadMonitor(card:card,entry:0,depth:depth)==nil
        else {throw invalid}
        func make(_ name:String?=nil,_ rid:UInt64?=nil,_ slots:InputDepth?=nil)->FullReadMonitor {
            FullReadMonitor(card:name ?? card,entry:rid ?? entry,depth:slots ?? depth)!
        }
        let viewer=make()
        let wrong=[make(card=="A" ? "B":"A"),make(nil,entry==1 ? 2:1),
                   make(nil,nil,depth == .two ? .four:.two)]
        let repeated=make(),stale=make(),skipped=make()
        audit.preview(stale)
        var peaks=[FullReadMonitor.Snapshot]()
        var durations=[UInt64]()
        guard let empty=viewer.snapshot(),empty.pages==0,empty.plot==nil else {throw invalid}
        for page in 1...depth.pages {
            try autoreleasepool {
                try audit.accept(input.read(FullAnalogAudit.size))
                if page==1 {
                    for m in wrong { audit.preview(m) }
                    audit.preview(repeated)
                    audit.preview(repeated)
                    audit.preview(stale)
                }
                if page==2 {audit.preview(skipped)}
                let before=DispatchTime.now().uptimeNanoseconds
                audit.preview(viewer)
                let us=(DispatchTime.now().uptimeNanoseconds-before)/1000
                guard let now=viewer.snapshot(),now.card==card,now.pages==page,
                      now.totalPages==53*depth.rawValue,now.records==depth.rawValue,
                      now.plot?.number ?? 0 == page/53,viewer.snapshot()==now else {throw invalid}
                if page%53==0 {
                    peaks.append(now)
                    durations.append(us)
                } else {
                    guard now.plot==peaks.last?.plot else {throw invalid}
                }
            }
        }
        guard (wrong+[stale,repeated,skipped]).allSatisfy({$0.snapshot()==nil}) else {throw invalid}
        let (summary,bytes)=try audit.result()
        guard summary==header.summary,bytes.count==peaks.count else {throw invalid}
        _=try input.finish()
        for (i,s) in peaks.enumerated() {
            guard let plot=s.plot,plot.number==i+1,plot.referenceGroup==audit.records[i].origin.before else {throw invalid}
            guard plot.samples.count==51 else { throw invalid }
            for (n,pair) in plot.samples.enumerated() {
                let sample=2*plot.referenceGroup-25+n
                for lane in 0...1 {
                    let k=sample/2*8+lane*4+sample%2*2
                    let code=Int(Int8(bitPattern:bytes[i][k+1]))*4+Int(bytes[i][k]>>6)
                    guard code==pair[lane] else {throw invalid}
                }
            }
            try check(plot.record,raw:bytes[i],first:0,length:2639936)
            try check(plot.detail,raw:bytes[i],first:plot.referenceGroup-1024,length:2048)
        }
        if show {
            try render(peaks[0],folder,url.lastPathComponent)
            let copy=Saved(source:header.source)
            for fault in 0...3 {
                let test=make()
                let dest=folder.appendingPathComponent(UUID().uuidString)
                let source=try FullRecordInput(url)
                _=try source.read(65536)
                var last=0,atCommit=false,expected=false
                do {
                    _=try FullCaptureFile.write(to:dest,source:copy,preview:test,read:{ page in
                        guard last+1==page,let seen=test.snapshot(),seen.pages==page-1,
                              seen.plot?.number ?? 0 == last/53 else {throw invalid}
                        last=page
                        if page==54 && fault==0 {throw Inject.interrupted}
                        var data=try source.read(FullAnalogAudit.size)
                        if page==54 && fault==1 { data[8] ^= 1 }
                        if page==53 && fault==2 { data[6*8] ^= 1 }
                        return data
                    },commit:{
                        atCommit=true
                        guard test.snapshot()==peaks.last else {throw invalid}
                        throw Inject.commit
                    })
                } catch Inject.interrupted { expected=fault==0 && last==54 }
                  catch Inject.commit { expected=fault==3 && last==depth.pages }
                  catch { expected=(fault==1 && last==54) || (fault==2 && last==53) }
                guard expected,atCommit==(fault==3),test.snapshot()==nil,
                      !FileManager.default.fileExists(atPath:dest.path) else {throw invalid}
            }
        }
        viewer.invalidate()
        audit.preview(viewer)
        guard viewer.snapshot()==nil else {throw invalid}
        print(url.lastPathComponent,depth.pages,peaks.count,bytes.count*FullAnalogRecord.groups*4,
              durations.reduce(0,+),durations.max()!,show ? 10:6)
    }

    static func main() throws {
        let args=Array(CommandLine.arguments.dropFirst())
        guard args.count>=2 else {throw invalid}
        let dir=URL(fileURLWithPath:args[0],isDirectory:true)
        for (i,path) in args.dropFirst().enumerated() {
            let url=URL(fileURLWithPath:path)
            let m=String(decoding:try FullRecordInput(url).read(8),as:UTF8.self)
            let show=i==0 && m=="SD200B01"
            switch m {
            case "SD200B01":try verify(BurstSource.self,url,dir,show){($0.card,$0.table.registryID)}
            case "SD200F01":try verify(FullAnalogSource.self,url,dir,false){($0.card,$0.table.registryID)}
            case "SD200I01":try verify(InputSource.self,url,dir,false){($0.card,$0.table.registryID)}
            case "SD200M01":try verify(ManualSource.self,url,dir,false){($0.card,$0.table.registryID)}
            case "SD200T01":try verify(ReturnSource.self,url,dir,false){($0.card,$0.local.table.registryID)}
            default:throw invalid
            }
        }
        let items=try FileManager.default.contentsOfDirectory(atPath:dir.path)
        guard !items.contains(where:{$0.hasPrefix(".sd200-")}) else {throw invalid}
    }
}
