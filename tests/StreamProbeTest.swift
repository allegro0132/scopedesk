import Foundation

@main enum ProbeTest {
    static func bad(_ op:() throws -> Void) {
        do {
            try op()
            preconditionFailure("invalid probe data accepted")
        } catch {}
    }
    static func emit<T:Encodable>(_ x:T) throws {
        FileHandle.standardOutput.write(try DuoRecording.bytes(x))
        FileHandle.standardOutput.write(Data([10]))
    }
    static func scan(period:Int,input:Data) throws -> StreamProbe {
        var b=try StreamProbe.Builder(groups:input.count/8,periodNS:period)
        precondition(b.finish()==nil)
        var start=input.startIndex
        for n in [3,1,9,3840,114,262,307] where start<input.endIndex {
            let stop=min(input.endIndex,start+n*8)
            try b.append(input[start..<stop])
            start=stop
        }
        while start<input.endIndex {
            let stop=min(input.endIndex,start+3797*8)
            try b.append(input[start..<stop])
            start=stop
        }
        guard let r=b.finish() else {throw StreamProbe.invalid}
        bad {try b.append(Data(count:8))}
        precondition(b.finish()==nil)
        return r
    }
    static func main() throws {
        let a=CommandLine.arguments
        if a.count==3,let period=Int(a[1]) {
            let raw=FileHandle.standardInput.readDataToEndOfFile()
            let v=try scan(period:period,input:raw)
            try emit(v)
            try v.csv(card:"A").write(toFile:a[2],atomically:true,encoding:.utf8)
            return
        }
        let url=URL(fileURLWithPath:a[1])
        if a.count==2 {try emit(StreamProbe.read(url));return}
        for (n,p) in [(0,400),(-1,400),(180000001,1000),(1,500),(10,0)] {
            bad {_=try StreamProbe.Builder(groups:n,periodNS:p)}
        }
        for block in [Data(),Data(count:9),Data(count:PXIeStreamBlockBytes+8),Data(count:24),
                      Data([1,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0])] {
            var b=try StreamProbe.Builder(groups:2,periodNS:600)
            bad {try b.append(block)}
            bad {try b.append(Data(count:16))}
            precondition(b.finish()==nil)
        }
        let fm=FileManager.default
        let tmp=url.deletingLastPathComponent().appendingPathComponent(UUID().uuidString+".pxstream")
        try fm.copyItem(at:url,to:tmp)
        defer {try? fm.removeItem(at:tmp)}
        let file=try RingFile.open(tmp)
        let x=try StreamProbe.measure(file)
        precondition(x.groups==file.report.groups)
        let f=try FileHandle(forUpdating:tmp)
        defer {try? f.close()}
        let end=try f.seekToEnd()
        func toggle(_ offset:UInt64) throws {
            try f.seek(toOffset:offset)
            let d=try f.read(upToCount:1)!
            try f.seek(toOffset:offset)
            try f.write(contentsOf:Data([d[0]^64]))
        }
        for offset in [end-1,0,end/2] {
            try toggle(offset)
            bad {_=try StreamProbe.measure(file)}
            try toggle(offset)
        }
        try f.truncate(atOffset:end-1)
        bad {_=try StreamProbe.measure(file)}
        let pair=URL(fileURLWithPath:a[2])
        bad {_=try StreamProbe.read(pair.deletingLastPathComponent().appendingPathComponent("A.pxstream"))}
        try emit(x)
    }
}
