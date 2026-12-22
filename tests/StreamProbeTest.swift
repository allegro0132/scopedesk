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
    /// Continuous rectangular waves at every supported bulk rate. Build
    /// just a repeated pair of periods plus one block, never the acquisition.
    static func profiles(full:Bool) throws {
        func gcd(_ a:Int,_ b:Int)->Int {b==0 ? a:gcd(b,a%b)}
        let rates=BulkRate.allCases.filter(\.turns)
        let start=DispatchTime.now().uptimeNanoseconds
        var bytes=0
        for rate in rates {
            let layout=RingLayout(bulk:rate),ns=rate.periodNS
            let span=layout.block/8
            let limit=layout.logicalLimit(rate.seconds)*(PXIeStreamBlockBytes/8)
            let period=2_000_000/gcd(ns,2_000_000)
            let groups=full ? limit:min(limit,span*2+(39_000_000+ns-1)/ns)
            bad {_=try StreamProbe.Builder(groups:limit+1,periodNS:ns,bulk:rate)}
            var oversize=try StreamProbe.Builder(groups:limit,periodNS:ns,bulk:rate)
            bad {try oversize.append(Data(count:layout.block+8))}
            bad {_=try StreamProbe.Builder(groups:groups,periodNS:ns+1,bulk:rate)}
            var builder=try StreamProbe.Builder(groups:groups,periodNS:ns,bulk:rate)
            precondition(builder.maxBlock==span*8 && builder.seedCount==(32_000_000+ns-1)/ns && builder.seedCount<=2_666_667)
            var cycle=Data(count:1+8*(period+span))
            // Force a rising edge on the first block boundary. Include
            // inverted polarity, a clipped lane and a clean 500 Hz lane.
            cycle.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                for i in 0..<(period+span) {
                    let phase=(i+((span+period-1)/period)*period-span)*ns
                    let x:Int16=phase%1_000_000<500000 ? 100:-100
                    let y:Int16=phase%2_000_000<1000000 ? -150:150
                    var v=SIMD4<Int16>(x,-512,-x,y)
                    v=(v &<< 6)
                    raw.storeBytes(of:v,toByteOffset:1+i*8,as:SIMD4<Int16>.self)
                }
            }
            var offset=0
            while offset<groups {
                let count=min(span,groups-offset),i=1+(offset%period)*8
                try builder.append(cycle[i..<(i+count*8)])
                offset+=count
            }
            guard let r=builder.finish(),r.groups==groups,r.candidateLanes==[0,2],
                  r.lanes[1].railSamples==groups,r.lanes[3].reasons.contains(.period),
                  r.lanes[0].worstPeriodErrorGroups!<1,r.lanes[2].worstWidthErrorGroups!<=1
            else {throw StreamProbe.invalid}
            bytes+=r.groups*8
            print("Probe profile",rate.rawValue,ns,"ns",r.groups,"groups",r.lanes[0].completeCycles,"cycles")
        }
        let elapsed=DispatchTime.now().uptimeNanoseconds-start
        print("Probe profiles passed",rates.count,"rates",bytes,"bytes",elapsed/1000,"us")
    }
    static func main() throws {
        let a=CommandLine.arguments
        if a.count==2,["--profiles","--full-profiles"].contains(a[1]) {
            try profiles(full:a[1]=="--full-profiles")
            return
        }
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
