import Foundation
import CryptoKit

extension ApertureTests {
    /// Check every decoded sample in every page against its position in the
    /// independent, contiguous NPY array. Optional tests use real acquisitions.
    static func archivePages(_ args:[String]) throws {
        for path in args {
            let root=URL(fileURLWithPath:path).standardizedFileURL
            let r=try DeskPhaseArchive.open(root)
            let data=try Data(contentsOf:root.appendingPathComponent("index.json"))
            let json=try JSONSerialization.jsonObject(with:data) as! [String:Any]
            let arrays=json["arrays"] as! [[String:Any]]
            let report=json["report"] as! [String:Any]
            let segments=report["segments"] as! [[String:Any]]
            let total=r.slots.count*FullAnalogFile.pages
            let levels=report["levels"] as? [[String:Any]]
            let channels=report["inputs"] as! [String]
            precondition(r.inputs==channels && r.slots.count==arrays.count)
            var samples=0
            for k in r.slots {
                let file=root.appendingPathComponent(arrays[k]["file"] as! String)
                let payload=try Data(contentsOf:file,options:.mappedIfSafe)
                let t0=arrays[k]["firstTimeS"] as! Double
                let first=2*(segments[k]["firstGroup"] as! Int)
                var rows=0
                for page in 1...FullAnalogFile.pages {
                    let f=try r.frame(slot:k,page:page)
                    precondition(f.first==first+rows && f.channels==channels && f.intervalS==4e-10)
                    precondition(abs(f.startS!-t0-Double(rows)*4e-10)<2e-18)
                    precondition(f.nominalClock && f.metadata.details["hardwareClockAdjusted"]=="false")
                    precondition(f.metadata.details["originalVerified"]=="false" && f.metadata.details["relativeDelayVerified"]=="false")
                    for (j,c) in channels.enumerated() {
                        let x=f.values[c]!
                        payload.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                            for i in x.indices {
                                let offset=128+4*((rows+i)*channels.count+j)
                                let bits=UInt32(littleEndian:raw.loadUnaligned(fromByteOffset:offset,as:UInt32.self))
                                precondition(x[i]==Double(Float(bitPattern:bits)))
                            }
                        }
                    }
                    if page==r.focus {
                        for d in r.displays where d != .codes {
                            let m=try r.frame(slot:k,page:page,display:d)
                            precondition(m.first==f.first && m.startS==f.startS && m.unit==ScopeFrame.estimatedMV)
                            for (j,c) in channels.enumerated() {
                                let l=levels![j]
                                let factor=l["mvPerCode"] as! Double
                                let zero=l["tableZeroMV"] as! Double
                                let open=l["openMeanCode"] as? Double
                                let x=f.values[c]!,y=m.values[c]!
                                for i in x.indices {
                                    let expected=open.map{(x[i]-$0)*factor*Double(d.factor)} ?? x[i]*factor+zero
                                    precondition(abs(expected-y[i])<1e-9)
                                }
                            }
                        }
                    }
                    rows+=f.count
                }
                precondition(128+4*channels.count*rows==payload.count)
                samples+=rows*channels.count
            }
            for d in ScopeFrame.FIRDisplay.allCases where !r.displays.contains(d) {
                reject {_=try r.frame(slot:0,page:r.focus,display:d)}
            }
            reject {_=try r.frame(slot:r.slots.count,page:r.focus)}
            reject {_=try r.frame(slot:0,page:Int.max)}
            print("Phase replay",channels,total,"pages",samples,"samples",r.displays.count,"units")
        }
    }

    static func clockAverage(_ paths:[String]) throws {
        var checked=0
        for path in paths {
            let r=try DeskPhaseArchive.open(URL(fileURLWithPath:path))
            for slot in r.slots {
                var base:DeskCycleMean?
                for unit in r.displays {
                    let f=try r.frame(slot:slot,page:r.focus,display:unit)
                    let result=try DeskCycleMean.measure(f,near:r.nominalHz)
                    guard abs(result.frequencyHz-99_996_700)<1_000 else {throw DeskCycleMean.weak}
                    if let a=base {
                        precondition(abs(a.frequencyHz-result.frequencyHz)<1e-5)
                        precondition(abs((a.phaseDeg ?? 0)-(result.phaseDeg ?? 0))<1e-8)
                    } else {base=result}
                    precondition(result.counts.reduce(0,+)==result.samples.count)
                    let quality=result.traces.map{$0.peak}
                    print("Cycles",slot+1,unit.rawValue,result.cycles,result.frequencyHz,result.phaseDeg ?? 0,
                          quality,result.traces.map{$0.phaseSpanDeg},result.counts.min()!,result.counts.max()!)
                    checked+=1
                }
            }
        }
        print("Reference pages and units checked",checked)
    }

    static func meanModel() throws {
        let n=240000
        typealias Mean=DeskCycleMean
        var seed:UInt64=710
        func noise() -> Double {
            seed=seed &* 6364136223846793005 &+ 1442695040888963407
            return Double(seed>>32)/Double(UInt32.max)*2-1
        }
        func make(_ hz:Double,_ f2:Double,phase:Double=0.75,tone:Double=1,drift:Bool=false,
                  noisy:Bool=false,jump:Bool=false,count:Int=n,t0:Double = -0.000018352) throws -> ScopeFrame {
            var values=[String:[Double]]()
            for name in ["A0","B1"] {
                let f=name=="A0" ? hz:f2
                let base=name=="A0" ? 112.0:2.0
                var y=[Double]()
                y.reserveCapacity(count)
                for j in 0..<count {
                    let x=Double(j)/2.5e9
                    let shift=(name=="A0" ? 0:phase)+(jump && j>=n/2 ? 1.2:0)
                    let p=2*Double.pi*f*x+shift+(drift ? 1e10*x*x:0)
                    y.append(base+tone*cos(p)+(noisy ? 2*noise():0))
                }
                values[name]=y
            }
            var details=["simulated":"true","timingMode":"nominal"]
            ScopeFrame.FIRDisplay.codes.describe(&details,band:.fundamental)
            return try ScopeFrame(channels:["A0","B1"],values:values,unit:"code",startS:t0,intervalS:4e-10,
                                  source:"test",first:0,metadata:.init(format:"SD200-FIR",origin:"simulation",totalSamples:count,details:details))
        }
        for hz in [2e6,99_996_700,100e6,173_182_200,312.5e6,499_500_000,500e6] {
            let f=try make(hz,hz)
            let measured=try Mean.measure(f,near:hz)
            let zero=try Mean.measure(make(hz,hz,t0:0),near:hz)
            for value in [measured,zero] {
                precondition(value.simulated && value.samples.count==value.counts.reduce(0,+))
                precondition(abs(value.frequencyHz-hz)<50 && abs(value.phaseDeg!-0.75*180/Double.pi)<0.05)
                precondition(value.counts.allSatisfy{$0>16} && value.timesPS.allSatisfy{$0>=0 && $0<value.periodPS})
                precondition(value.traces.allSatisfy{abs($0.peak-1)<0.001})
                precondition(value.csv().split(separator:10).count==value.counts.count+1)
            }
        }
        let noisy=try Mean.measure(make(99_996_700,99_996_700,noisy:true),near:100e6)
        precondition(abs(noisy.frequencyHz-99_996_700)<500 && abs(noisy.phaseDeg!-0.75*180/Double.pi)<1.5)
        reject{_=try Mean.measure(make(100e6,100e6,tone:0,noisy:true),near:100e6)}
        reject{_=try Mean.measure(make(100e6,100e6,tone:0),near:100e6)}
        reject{_=try Mean.measure(make(100e6,100_012_000),near:100e6)}
        reject{_=try Mean.measure(make(100e6,100e6,drift:true),near:100e6)}
        reject{_=try Mean.measure(make(100e6,100e6,jump:true),near:100e6)}
        reject{_=try Mean.measure(make(100e6,100e6,count:1024),near:100e6)}
        reject{_=try Mean.measure(make(100e6,100e6),near:24e6)}
        reject{_=try Mean.measure(make(100e6,100e6),near:.nan)}
        print("Cycle average · 14 exact, 1 weak periodic, 8 refusals")
    }

    static func archiveDamage() throws {
        typealias Object=[String:Any]
        let fm=FileManager.default
        let root=fm.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString+".pxphase")
        try fm.createDirectory(at:root,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:root)}
        let index=root.appendingPathComponent("index.json"),npy=root.appendingPathComponent("segment-1.npy")
        let shape=[(FullAnalogRecord.groups-2*DSP.radius)*2,1]
        var bytes=try DeskAperture.Arrays.header(shape)
        bytes.append(Data(count:4*shape[0]))
        func digest()->String {SHA256.hash(data:bytes).map{String(format:"%02x",$0)}.joined()}
        let hash=digest()
        let level:Object=["input":"A0","tableSHA256":hash,"offsetDAC":32768,"mvPerCode":1.0,
                          "tableZeroMV":0,"voltageVerified":false]
        let segment:Object=["firstGroup":40,"groups":shape[0]/2,"segment":1,"appliedDelayPS":0,"railCounts":[0,0]]
        let pair:Object=["oddMinusEvenCode":0,"oddOverEven":1,"skewPS":0]
        let report:Object=["format":"ScopeDesk.Interleave.1","simulated":true,"acquisitionMode":"fullRate",
                           "fileSHA256":hash,"referenceSHA256":hash,"inputs":["A0"],"corrections":[pair],
                           "nominalHz":100e6,"referenceHz":100e6,"sampleIntervalPS":400,"taps":81,
                           "nominalClock":true,"absoluteDelayVerified":false,"timebaseVerified":false,
                           "hardwareClockAdjusted":true,"levels":[level],"segments":[segment]]
        let array:Object=["file":npy.lastPathComponent,"segment":1,"sha256":hash,"shape":shape,
                          "firstTimeS":Double(40-PXIeDepthPre)*8e-10]
        let top:Object=["format":"SD200-FIR-1","dtype":"<f4","unit":"ADC code","intervalS":4e-10]
        func write(_ a:Object=[:],_ r:Object=[:],_ m:Object=[:]) throws {
            var x=top.merging(m){$1}
            x["arrays"]=[array.merging(a){$1}]
            x["report"]=report.merging(r){$1}
            try JSONSerialization.data(withJSONObject:x,options:[.sortedKeys,.prettyPrinted]).write(to:index)
        }
        try bytes.write(to:npy)
        try write()
        let archive=try DeskPhaseArchive.open(root)
        let selection=DeskPhaseSelection(archive)
        let page=try selection.frame()
        precondition(page.metadata.origin=="simulation" && page.metadata.details["hardwareClockAdjusted"]=="false")
        precondition(archive.displays==[.codes,.input] && page.count==240000)
        precondition(DeskPhaseArchive.folder(for:index)?.path==root.path && DeskPhaseArchive.folder(for:npy)==nil)
        var count=0
        func fail() {reject {_=try DeskPhaseArchive.open(root)};count+=1}
        for a:Object in [["file":"../segment-1.npy"],["file":"a.npy"],["segment":0],["sha256":"abc"],
                         ["shape":[Int.max,1]],["firstTimeS":1e100],["tdcFractionOfGroup":0.1],["tdcFractionOfGroup":1.0]] {
            try write(a);fail()
        }
        for x:Object in [["format":"SD200-FIR-2"],["intervalS":0],["dtype":"<f8"],["unit":"V"]] {
            try write([:],[:],x);fail()
        }
        for x:Object in [["format":"ScopeDesk.Interleave.2"],["timebaseVerified":true],["absoluteDelayVerified":true],
                         ["segments":[]],["segments":[segment.merging(["firstGroup":Int.max]){$1}]],
                         ["segments":[segment.merging(["fifthShares":[1,1]]){$1}]],
                         ["inputs":["A7"]],["inputs":["A0","A0"]],["referenceHz":500e6],
                         ["nominalHz":0],["taps":82],["sampleIntervalPS":800],["corrections":[]],
                         ["corrections":[pair.merging(["oddOverEven":0]){$1}]]] {
            try write([:],x);fail()
        }
        for change:Object in [["input":"A1"],["tableSHA256":"?"],["voltageVerified":true],["offsetDAC":-1],
                              ["mvPerCode":1e30],["openMeanCode":10],["declaredProbeFactor":10]] {
            try write([:],["levels":[level.merging(change){$1}]]);fail()
        }
        try write([:],["simulated":false])
        reject {_=try selection.frame()}
        try write()
        let extra=root.appendingPathComponent("unknown")
        try Data().write(to:extra)
        fail()
        try fm.removeItem(at:extra)
        for (position,value) in [(0,UInt32(0)),(128,Float.nan.bitPattern),(256,Float.infinity.bitPattern),
                                  (bytes.count-4,Float(-4500).bitPattern)] {
            let save=bytes[position..<(position+4)]
            withUnsafeBytes(of:value.littleEndian){bytes.replaceSubrange(position..<(position+4),with:$0)}
            try bytes.write(to:npy)
            try write(["sha256":digest()])
            fail()
            bytes.replaceSubrange(position..<(position+4),with:save)
        }
        try write()
        try bytes.dropLast().write(to:npy)
        fail()
        bytes[bytes.count-1]=1
        try bytes.write(to:npy)
        fail()
        reject {_=try selection.frame()}
        try fm.moveItem(at:npy,to:extra)
        try fm.createSymbolicLink(at:npy,withDestinationURL:extra)
        reject {_=try selection.frame()}
        try fm.removeItem(at:npy)
        try fm.linkItem(at:extra,to:npy)
        reject {_=try selection.frame()}
        print("Corrected archive ·",count,"damaged exports rejected, changed index, payload and links rejected between pages")
    }
}
