import Foundation

@main
struct DirectTests {
    static func reject<T>(_ action:() throws -> T) {
        do { _=try action(); fatalError("unexpected direct success") } catch {}
    }
    static func main() throws {
        let dir=URL(fileURLWithPath:CommandLine.arguments[1])
        if CommandLine.arguments.last=="--shared" {try paired(dir);return}
        let ids=["A":"0x123","B":"0x124"]
        let v=TopazClient.version
        let cold=[["PCICommand":0],["PCICommand":0]]
        func can(_ probes:[[String:Int]],_ mode:AcquisitionMode,_ cached:Bool,_ pass:FinitePass = .first) -> Bool {
            DirectRequest.eligible(probes,mode:mode,pass:pass,cached:cached)
        }
        for which in [AcquisitionMode.finite,.continuous] {
            precondition(can(cold,which,false) && !can(cold,which,true))
            precondition(!can(cold,which,false,.second))
            for key in ["PCICommand","PreviewFailure","ResponseFailure","StreamFailure","LinkRetained","RecordFailure","WaveFailure"] {
                for i in 0..<2 {
                    var p=cold
                    p[i][key]=1
                    precondition(!can(p,which,false) && !can(p,which,true))
                }
            }
        }
        var passive=cold
        passive[0]["ListenReady"]=1
        precondition(!can(passive,.continuous,false) && !can(passive,.finite,false))
        let ready=["PCICommand":0,"StreamPrior":0,"StreamReady":1,"StreamFailure":0,"StreamFlags":0x7c7f,
                   "StreamEntered":PXIeStreamBlocks,"StreamCompleted":PXIeStreamBlocks,
                   "StreamMatches":PXIeStreamBlocks-1,"StreamDivisor":PXIeStreamDivisor,
                   "StreamIdle":1,"StreamStopped":65535,"StreamRetained":0,"StreamRestored":1,
                   "StreamBias":PXIeStreamBiasProof,"StreamStable":PXIeStreamStride-256]
        precondition(can([ready,ready],.continuous,true))
        precondition(!can([ready,ready],.continuous,false) && !can([ready,ready],.finite,false))
        precondition(!can([ready,cold[0]],.continuous,true) && !can([ready,cold[0]],.finite,false))
        for key in ready.keys {
            var damaged=ready
            damaged[key]=nil
            precondition(!can([damaged,ready],.continuous,true))
        }
        var selectors=[Int:[UInt64]]()
        while let line=readLine() {
            let parts=line.split(separator:" ")
            precondition(parts.count==17)
            let key=Int(parts[0])!
            precondition(selectors[key]==nil)
            selectors[key]=parts.dropFirst().map { UInt64($0)! }
        }
        func simulated(_ role:String) throws -> StreamBlocks {
            try StreamBlocks(card:role,id:ids[role]!,summary:selectors[PXIeStreamRun]!) { key in
                guard let value=selectors[key] else { throw ScopeError("missing simulated selector") }
                return value
            }
        }
        let a=try simulated("A"), b=try simulated("B")
        #if PXIE_TEST_PREVIEW
        try preview(a)
        #endif
        precondition(a.verified && b.verified)
        func begin(_ targets:[String:String],_ pass:FinitePass = .first) throws -> DirectOutput {
            try .init(directory:dir,version:v,mode:.continuous,pass:pass,ids:targets)
        }
        reject { try begin(["A":"0x123","B":"0x123"]) }
        reject { try begin(["A":"0x","B":"0x124"]) }
        reject { try begin(ids,.second) }
        var output=try begin(ids)
        reject { try begin(ids) }
        reject { try output.add(b) }
        reject { try output.finish(cached:true) }
        try output.add(a)
        reject { try output.add(a) }
        reject { try output.finish(cached:true) }
        let name="v\(v)-session.json"
        precondition(!FileManager.default.fileExists(atPath:dir.appendingPathComponent(name).path))
        try output.add(b)
        reject { try output.add(b) }
        let path=try output.finish(cached:true)
        reject { try output.finish(cached:false) }
        let copy=try Data(contentsOf:path)
        precondition(copy.count<4*1024*1024)
        for role in ["A","B"] {
            let rawURL=dir.appendingPathComponent("v\(v)-\(role)-blocks.raw")
            let saved=try Data(contentsOf:rawURL)
            let expected=try (role=="A" ? a : b).data()
            precondition(saved==expected)
            let played=try DMAWindow.open(path,selection:role+"S")
            precondition(played.available==["AS","BS"] && played.values.count==saved.count/2)
            precondition(played.streamBlockCount==PXIeStreamBlocks && played.activeProgress?.count==PXIeStreamBlocks+1)
            let tail=dir.appendingPathComponent("v\(v)-\(role)-tail.raw")
            var bytes=try Data(contentsOf:tail)
            bytes[0]^=64
            try bytes.write(to:tail)
            reject { try DMAWindow.open(path,selection:role+"S") }
            bytes[0]^=64
            try bytes.write(to:tail)
        }
        print("Direct pair: ordered commit, exact DMA data, both window sets and tail rejection passed")
    }
}
