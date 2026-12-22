import Foundation

@main enum StepRingTests {
    static func main() throws {
        let args=CommandLine.arguments
        let tag=Int(PXIeRingAnalogSetupTag)
        let valid=[0x51b10000,0x51b20002,0x51b30000,0x51b30002,0x51b34000,0x51b40002]
        var accepted=0
        for n in 0..<0x100000 {
            let word=tag|n
            let decoded=StartProof.setupSelector(word,tag:tag)
            if let decoded {
                precondition(valid.contains(word) && decoded==word&0xffff)
                accepted+=1
            }
        }
        precondition(accepted==valid.count)
        for value in valid {
            precondition(StartProof.setupSelector(value,tag:Int(PXIeRingPulseSetupTag))==nil)
            precondition(StartProof.setupSelector(value|(1<<32),tag:tag)==nil)
        }
        if args.count==2 && args[1]=="--selector" {
            print("Local START: six allowed combinations, 1,048,570 invalid payloads rejected")
            return
        }
        let root=URL(fileURLWithPath:args[1])
        let data=try Data(contentsOf:URL(fileURLWithPath:args[2]),options:.mappedIfSafe)
        let version=Int(PXIeStampAPI)-0x51600000+5
        var offset=0
        func words(_ at:Int,_ n:Int=16) -> [UInt64] {
            data.withUnsafeBytes { (b:UnsafeRawBufferPointer) in
                (0..<n).map {b.loadUnaligned(fromByteOffset:at+8*$0,as:UInt64.self)}
            }
        }
        func take(_ n:Int) -> [UInt64] {
            defer {offset+=n*8}
            return words(offset,n)
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:take(16)) {_,n in take(n/8)}
        let profile=TomicProfile(table,card:"A",registryID:table.registryID)!.forTest(1000,bandMHz:20)!
        var rejected=0,good=0
        for key in [1,2,67,68] {
            for frames in [3,1042] {
                let base=offset,width=RingWriter.frameBytes
                let h=base+width*frames
                let summary=words(h+32),control=words(h+160),trace=words(h+288)
                offset=h+424
                var keys=["Key","Offset0","Offset1","Cap0","Cap1","Commands","Writes","AtArm","ReadyPolls",
                          "WaitUS","SetupUS","ReleaseUS","IdleChecks","Returned","Phase","Failure","Ready"]
                keys+=(0..<9).map{"Step"+String($0)}
                keys+=["Tag","DAC","From","Before","Active","After","Checks","Modes","Inputs","Other",
                       "Selected","Elapsed"].map{"Step"+$0}
                let f=Dictionary(uniqueKeysWithValues:zip(keys.map{"RingFront"+$0},take(keys.count).map{Int($0)}))
                func pressed(_ dict:[String:Int])->RingFront {
                    RingFront(binding:0x1c8,tableSHA256:profile.sha256,fields:dict)
                }
                let receipt=pressed(f)
                let localReadback=frames==3
                let origin="RingFrontStep"
                precondition(f[origin+"Active"]!&0xffffffff==(localReadback ? 0x47:0x46))
                precondition(f[origin+"Before"]!&0xffffffff==(localReadback ? 0x51b40002:0x51b20002))
                precondition(RingStep.decode(f,version:237)==nil)
                var legacy=f
                legacy[origin+"Before"]=(legacy[origin+"Before"]! & ~0xffffffff) | 2
                precondition(RingStep.decode(legacy,version:version)==nil)
                precondition(RingStep.decode(legacy,version:237) != nil)
                precondition((RingStep.decode(legacy,version:229)==nil)==localReadback)
                for value in [0,2,0x4000,0x51a40002,0x51b10002,0x51b20000,0x51b40000,0x51b44000,0x51b50002] {
                    var damaged=f
                    damaged[origin+"Before"]=(damaged[origin+"Before"]! & ~0xffffffff) | value
                    precondition(RingStep.decode(damaged,version:version)==nil)
                    rejected+=1
                }
                if localReadback {
                    for (name,value) in [("Before",0),("Before",0x4000),("Active",0x45),("Active",0x48),
                                         ("After",0),("After",2),("After",0x4000),("After",0x47)] {
                        var damaged=f
                        damaged[origin+name]=(damaged[origin+name]! & ~0xffffffff) | value
                        precondition(RingStep.decode(damaged,version:version)==nil)
                        rejected+=1
                    }
                }
                guard receipt.valid(version:version),let step=receipt.stimulus(version),step.key==key,
                      !receipt.valid(version:205),step.matches(profile),
                      !step.matches(TomicProfile(table,card:"A",registryID:table.registryID)!.forTest(1000,bandMHz:175)!),
                      step.trace==Array(trace[11...13]) else {fatalError("stimulus \(key) \(f)")}
                let dir=root.appendingPathComponent("step-\(key)-\(frames)")
                try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
                let writer=try RingWriter(folder:dir,card:"A",id:"0x1c8",seconds:40,version:version)
                for i in 0..<frames {
                    let at=base+i*width
                    let item=data.subdata(in:at..<at+width)
                    try writer.append(item,receivedUS:UInt64(400000+i*38400),published:UInt32(i+1))
                }
                let file=try writer.finish(summary:summary,control:control,trace:trace,origin:"fixture",front:receipt)
                let reopened=try RingFile.open(file.url)
                let r=reopened.report
                precondition(file.report==r && r.stimulus==step && !r.hasPairedColumns && r.pairedArm==nil)
                precondition(r.frames==frames && r.groups==frames*3840 && r.settlingGroups>=3000 && r.settlingGroups<4400)
                precondition(r.stats.matches==frames-1 && !r.calibrated && !r.timebaseVerified)
                for k in f.keys {
                    for replacement in [Int.min,-1,Int.max] {
                        var sample=f
                        sample[k]=replacement
                        precondition(!pressed(sample).valid(version:version),k)
                        rejected+=1
                    }
                    var missing=f
                    missing.removeValue(forKey:k)
                    precondition(!pressed(missing).valid(version:version))
                    rejected+=1
                }
                for k in ["DAC","From"] {
                    var t=f
                    t["RingFrontStep"+k]! ^= 1
                    precondition(pressed(t).stimulus(version)?.matches(profile) != true)
                    rejected+=1
                }
                for j in 0..<9 {
                    var changed=f
                    changed["RingFrontStep"+String(j)]! ^= 1<<32
                    precondition(!pressed(changed).valid(version:version))
                    rejected+=1
                }
                good+=1
            }
        }
        precondition(data.count==offset && good==8)
        print("Analog start stream: \(good) archives, \(rejected) malformed fields rejected")
    }
}
