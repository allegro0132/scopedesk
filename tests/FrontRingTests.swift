import Foundation

@main struct FrontRingTests {
    static func main() throws {
        let root=URL(fileURLWithPath:CommandLine.arguments[1])
        if CommandLine.arguments.count==3 && ["--large-forward","--turn-forward","--large-stalled"].contains(CommandLine.arguments[2]) {
            return try liveTurnMemory(root,large:CommandLine.arguments[2] != "--turn-forward",
                                      forward:true,slow:CommandLine.arguments[2]=="--large-stalled")
        }
        if CommandLine.arguments.count==3 && ["--large-feed","--large-local"].contains(CommandLine.arguments[2]) {
            return try liveTurnMemory(root,large:true,replay:CommandLine.arguments[2]=="--large-feed")
        }
        if CommandLine.arguments.count==3 {
            let mode=CommandLine.arguments[2]
            if ["--fast-feed","--fast-local","--fast-forward","--fast-stalled"].contains(mode) {
                return try liveTurnMemory(root,large:true,eight:true,forward:["--fast-forward","--fast-stalled"].contains(mode),
                                          slow:mode=="--fast-stalled",replay:mode=="--fast-feed",fast:true)
            }
            if ["--fast","--fast-save"].contains(mode) {
                return try bulkWindow(root,turns:true,saveTurn:mode=="--fast-save",large:true,eight:true,d15:true)
            }
        }
        if CommandLine.arguments.count==3 && ["--eight-feed","--eight-forward","--eight-local","--eight-stalled"].contains(CommandLine.arguments[2]) {
            let mode=CommandLine.arguments[2]
            return try liveTurnMemory(root,large:true,eight:true,forward:["--eight-forward","--eight-stalled"].contains(mode),
                                      slow:mode=="--eight-stalled",replay:mode=="--eight-feed")
        }
        if CommandLine.arguments.count==3 && ["--eight","--eight-save"].contains(CommandLine.arguments[2]) {
            return try bulkWindow(root,turns:true,saveTurn:CommandLine.arguments[2]=="--eight-save",large:true,eight:true)
        }
        if CommandLine.arguments.count==3 && ["--large","--large-save"].contains(CommandLine.arguments[2]) {
            return try bulkWindow(root,turns:true,saveTurn:CommandLine.arguments[2]=="--large-save",large:true)
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[2]=="--turn-feed" {
            return try liveTurnMemory(root)
        }
        if CommandLine.arguments.count==3 && ["--turns","--turns-save"].contains(CommandLine.arguments[2]) {
            return try bulkWindow(root,turns:true,saveTurn:CommandLine.arguments[2]=="--turns-save")
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[2]=="--bulk" {
            return try bulkWindow(root)
        }
        if CommandLine.arguments.count==3 && CommandLine.arguments[2]=="--bulk-queued" {
            return try bulkWindow(root,queued:true)
        }
        if CommandLine.arguments.count==4 && CommandLine.arguments[2]=="--double-window" {
            return try doubleWindow(root,URL(fileURLWithPath:CommandLine.arguments[3]))
        }
        if CommandLine.arguments.count==4 && CommandLine.arguments[2]=="--front-clock" {
            return try sweep(root,URL(fileURLWithPath:CommandLine.arguments[3]),complete:false,ordinary:true)
        }
        if CommandLine.arguments.count>=4 {
            let full=CommandLine.arguments.count==5
            precondition(CommandLine.arguments.count<=5 && (!full || CommandLine.arguments[4]=="--complete"))
            try sweep(root,URL(fileURLWithPath:CommandLine.arguments[3]),complete:full)
            if full {return}
        }
        let raw=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[2]))
        let width=RingWriter.frameBytes
        let stride=width*2+424+14*8
        precondition(raw.count==13*stride)
        let version=Int(PXIeStampAPI)-0x51600000+5
        var cases=0
        for slot in 0..<13 {
            let timing=slot==12
            let base=stride*slot
            let h=base+2*width
            func words(_ at:Int,_ n:Int=16)->[UInt64] {
                raw.withUnsafeBytes {p in
                    (0..<n).map {p.loadUnaligned(fromByteOffset:at+8*$0,as:UInt64.self)}
                }
            }
            let names=["Key","Offset0","Offset1","Cap0","Cap1","Commands","Writes","AtArm","ReadyPolls",
                       "WaitUS","SetupUS","ReleaseUS","IdleChecks","Returned","Phase","Failure","Ready"]
            let data=words(h+424,13).map{Int($0)}+[1,5,0,1]
            var fields=Dictionary(uniqueKeysWithValues:zip(names.map{"RingFront"+$0},data))
            let proof=words(h+424+13*8,1)[0]
            if proof != 0 {fields["RingFrontTermination"]=Int(proof)}
            func front(_ p:[String:Int])->RingFront {
                RingFront(binding:456,tableSHA256:String(repeating:"c",count:64),fields:p)
            }
            let receipt=front(fields)
            let mv=[10000,1000,10000,1000,10000,1000,10000,1000,50,5000,50000,50,10000][slot]
            let band=slot%2==0 ? 20:300
            let other=slot==10 ? 2000:slot==11 ? 5000:mv
            let filter=slot==10 ? 300:slot==11 ? 175:band
            let split=slot>=10 && !timing
            precondition(receipt.split==split && receipt.rangesMV==[mv,other] && receipt.bandsMHz==[band,filter])
            if split {precondition(!receipt.valid(version:149))}
            precondition(receipt.rangeMV==mv && receipt.bandMHz==band && receipt.valid(version:version))
            let expected=[[0,0],[0,0],[-4,3],[2,-1],[-4,3],[2,-1],[0,0],[2,-1],[-4,3],[0,0],[-3,4],[2,0],[0,0]][slot]
            let ac=[0,0,0,0,1,2,3,1,3,0,1,2,0][slot]
            let term=timing ? 0:split ? slot-8:max(0,slot-6)
            precondition(receipt.loadMask==term && receipt.valid(version:140)==(term==0))
            for i in 0...1 {
                let loaded=term&(1<<i) != 0
                precondition(receipt.impedanceOhms[i]==(loaded ? 50:1_000_000))
                let qualified=i==0 ? band:filter
                precondition(receipt.bandwidthMHz[i]==(qualified==300 && loaded ? 500:qualified))
            }
            if term != 0 {
                precondition(proof==UInt64(0x0c030c03^term))
                var old=fields
                old.removeValue(forKey:"RingFrontTermination")
                precondition(front(old).valid(version:173) && !front(old).valid(version:version))
                for bit in 0..<32 {
                    var bad=fields
                    bad["RingFrontTermination"]! ^= 1<<bit
                    precondition(!front(bad).valid(version:version))
                }
                for (key,bit) in [("RingFrontKey",26),("RingFrontKey",27),("RingFrontKey",28),
                                  ("RingFrontAtArm",31),("RingFrontAtArm",29),("RingFrontWrites",2)] {
                    var bad=fields
                    bad[key]! ^= 1<<bit
                    precondition(!front(bad).valid(version:version))
                }
            }
            precondition(receipt.acMask==ac && receipt.valid(version:137)==(ac==0 && term==0))
            precondition(receipt.coupling==[ac&1==0 ? "DC":"AC",ac&2==0 ? "DC":"AC"])
            for k in ["RingFrontKey","RingFrontAtArm"] {
                var changed=fields
                changed[k]! ^= k=="RingFrontKey" ? (1<<24):(1<<16)
                precondition(!front(changed).valid(version:version))
            }
            precondition(receipt.steps(version:version)==expected)
            var legacy=fields
            legacy["RingFrontReadyPolls"]=256
            precondition(front(legacy).valid(version:124)==(slot<2 || timing))
            for n in [255,256,257,276,3012,3013] {
                var variant=fields
                variant["RingFrontReadyPolls"]=n
                precondition(front(variant).valid(version:127)==(ac==0 && term==0 && n<=256))
                precondition(front(variant).valid(version:128)==(ac==0 && term==0 && n<=3012))
            }
            if data[5]==20 { precondition(data[8]==276) }
            let seconds=timing ? 5:slot%2==0 ? 4:16
            let dir=root.appendingPathComponent((split ? "split-":term>0 ? "load"+String(term)+"-":ac>0 ? "ac"+String(ac)+"-":slot<2 ? "conditioned-":"held-")+String(seconds))
            try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
            let writer=try RingWriter(folder:dir,card:"A",id:"0x1c8",seconds:seconds,version:version)
            for i in 0..<2 {
                let start=base+i*width
                let item=raw.subdata(in:start..<start+width)
                try writer.append(item,receivedUS:UInt64(120000+i*20000),published:UInt32(i+1))
            }
            let file=try writer.finish(summary:words(h+32),control:words(h+160),trace:words(h+288),
                                       origin:"fixture",front:receipt)
            let reopened=try RingFile.open(file.url)
            precondition(reopened.report.hasPairedColumns)
            precondition(reopened.report.checkedInputClock==(timing || seconds==16))
            if timing {
                precondition(!RingReport.hasTwoInputs(500) && StreamBlocks.pairedClockTrace(reopened.report.trace))
                for i in 11...13 {
                    for bit in 0..<64 {
                        var copy=reopened.report.trace
                        copy[i] ^= UInt64(1)<<bit
                        precondition(!StreamBlocks.pairedClockTrace(copy))
                    }
                }
                precondition(!StreamBlocks.pairedClockTrace([]))
            }
            let stats=reopened.levels
            precondition(stats==file.levels && stats.groups==7680 && stats.card=="A" && stats.origin=="fixture")
            let dataPage=try reopened.page(1)
            for (index,values) in dataPage.columns.enumerated() {
                let codes=values.map(Int64.init),result=stats.lanes[index]
                let n=Double(codes.count),total=codes.reduce(0,+),squares=codes.reduce(0){$0+$1*$1}
                let ac=codes.map { pow(Double($0)-Double(total)/n,2) }.reduce(0,+)
                precondition(result.column==index && codes.count==stats.groups &&
                             result.sum==total && result.sumOfSquares==squares &&
                             result.minCode==Int(codes.min()!) && result.maxCode==Int(codes.max()!) &&
                             result.atMinRail==codes.filter{$0 == -512}.count &&
                             result.atMaxRail==codes.filter{$0 == 511}.count &&
                             result.mean==Double(total)/n && abs(result.acRMS-sqrt(ac/n))<1e-8 &&
                             result.rms==sqrt(Double(squares)/n))
            }
            var report=reopened.report
            precondition(report==file.report && report.front==receipt && report.finiteSource==PXIeRingAfterFront)
            precondition(report.frames==2 && report.stoppedEarly && report.round==1 && report.validPrior)
            var testBuilder=RingCodeLevels.Builder()
            var controlled=Data(count:width+16)
            let start=PXIeRingWords*8
            let codes=[-512,511,0,-1]
            for group in 0..<(PXIeStreamBlockBytes/8) {
                for (index,code) in codes.enumerated() {
                    let p=start+group*8+index*2
                    let w=Int16((group==0 && index==3 ? -2:code)*64)
                    controlled[p]=UInt8(truncatingIfNeeded:w)
                    controlled[p+1]=UInt8(truncatingIfNeeded:w>>8)
                }
            }
            // No group from the overlap, host receipt or last status vector can count twice.
            controlled[start+PXIeStreamBlockBytes]=1
            try testBuilder.append(controlled)
            try testBuilder.append(controlled)
            let result=try testBuilder.finish(report).lanes
            var total=RingCodeLevels.Builder(), rawPage=testBuilder, rawTotal=RingCodeLevels.Builder()
            let paired=try testBuilder.finishPage(into:&total,paired:true)
            let separate=try rawPage.finishPage(into:&rawTotal,paired:false)
            let merged=try total.finish(report).lanes, plain=try rawTotal.finish(report).lanes
            precondition(merged==result && plain==result && paired.number==1 && paired.groups==7680)
            precondition(paired.bands[0].atLowRail==7680 && paired.bands[1].atHighRail==7680)
            precondition(paired.bands[0].low == -512 && paired.bands[0].high==0 && paired.mean(0) == -256)
            precondition(paired.bands[1].high==511 && paired.bands[1].low == -2 && paired.bands[1].span==513)
            precondition(separate.bands.map(\.rails)==[7680,7680,0,0])
            let marks=RingOverview.Markers(lowestPage:1,highestPage:3,widestPage:4,railPages:[1,3,4])
            precondition(marks.nextRail(after:1)==3 && marks.nextRail(after:2)==3 && marks.nextRail(after:4)==1)
            do { _=try testBuilder.finishPage(into:&total,paired:true);preconditionFailure() } catch {}
            precondition(result[0].atMinRail==7680 && result[1].atMaxRail==7680 &&
                         result[0].acRMS==0 && result[1].rms==511 && result[2].rms==0 &&
                         abs(result[3].acRMS-sqrt(2.0/7680*(1-2.0/7680)))<1e-13)
            for offset in [start,start+2,start+PXIeStreamBlockBytes-4,start+PXIeStreamBlockBytes-2] {
                var sample=controlled
                sample[offset] |= 1
                var builder=RingCodeLevels.Builder()
                do { try builder.append(sample);preconditionFailure() } catch {}
            }
            var board=["ProbeVersion":version,"PCICommand":0,"CalReady":1,"CalMatched":63,"CalRestored":1,
                       "TrimStage":6,"TrimReady":1,"TrimFailure":0,"TrimRestored":1,"TrimApplied":15,
                       "TrimBefore":15,"TrimAfter":15,"TrimFlags":0x6003,"TrimStatus":8,"TrimWrites":236,
                       "AnalogReady":1,"AnalogFlags":0x4003,"AnalogStage":6,"AnalogFrames":7,
                       "AnalogFailure":0,"AnalogReturned":1,"AnalogMask0":3,"AnalogMask1":12,
                       "AnalogRangeMV":mv,"AnalogBandwidthMHz":band,"Recheck":2]
            if split {
                board.removeValue(forKey:"AnalogRangeMV")
                board.removeValue(forKey:"AnalogBandwidthMHz")
                board.merge(["AnalogSweep":receipt.presetKey,"AnalogRange0MV":mv,"AnalogBandwidth0MHz":band,
                             "AnalogRange1MV":other,"AnalogBandwidth1MHz":filter]){_,x in x}
                for field in ["AnalogSweep","AnalogRange0MV","AnalogBandwidth0MHz","AnalogRange1MV","AnalogBandwidth1MHz",
                              "AnalogRangeMV","AnalogBandwidthMHz","ProbeVersion"] {
                    var bad=board
                    bad[field,default:0] ^= 1
                    if field=="ProbeVersion" {bad[field]=149}
                    precondition(!RingFront.prepared(bad))
                }
            }
            precondition(RingReport.predecessor([board,board])==4)
            // Model only the two registry reads around the publication commit.
            // The recording itself must retain its fixture origin on disk.
            let device=RingReport(origin:"directDMA",card:report.card,registryID:report.registryID,
                                  probeVersion:version,seconds:seconds,summary:report.summary,control:report.control,
                                  trace:report.trace,stats:report.stats,sha256:report.sha256,
                                  referenceSource:report.referenceSource,calibrated:false,
                                  timebaseVerified:false,synchronized:false,front:receipt)
            var observed=board.merging(fields){_,x in x}
            let stream:[String:Int]=["RingLimit":RingReport.limit(seconds),"RingEarly":1,
                "RingHighWater":device.stats.peakOutstanding,"RingAck":device.stats.lastAcknowledgement,
                "StreamReady":1,"StreamPrior":0,"StreamFailure":0,"StreamFlags":0x7c7f,"StreamEntered":2,
                "StreamCompleted":2,"StreamMatches":1,"StreamBias":0,"StreamDivisor":device.divisor,
                "StreamIdle":1,"StreamStopped":65535,"StreamStable":Int(device.summary[2]&0xffffffff),
                "StreamRetained":0,"StreamRestored":1,"StreamReads":Int(device.control[2]&0xffffffff),
                "StreamWrites":Int(device.control[2]>>32),"RingSource":4,"RingRound":1,
                "RingClosed":0,"RingPrevious":0]
            observed.merge(stream){_,x in x}
            if !timing {
                precondition(!device.checkRegistry(observed,closed:false))
                observed["StreamClockSteps"]=seconds==16 ? 31:0
                observed["StreamClockRatio"]=seconds==16 ? 0x02000000|5000:1250
            }
            if timing {
                precondition(!device.checkRegistry(observed,closed:false))
                observed["StreamClockSteps"]=31
                observed["StreamClockRatio"]=0x020001f4
                precondition(!RingReport.accepts(5,version:190) && RingReport.accepts(5,version:191))
                precondition(RingReport.duration(limit:3256,divider:500)==5 && !RingReport.durations.contains(5))
                precondition(RingReport.nextRound([board,board],card:"A",seconds:5)==1)
                for i in 11...13 {
                    for bit in [0,32] {
                        var changed=report.trace
                        changed[i] ^= 1<<bit
                        let final=StreamBlocks.Point(report.summary,13)
                        precondition(!StreamBlocks.controller(report.summary,report.control,changed,count:2,
                            firstBytes:Int(report.control[8]),last:final,ring:true,periodNS:400))
                    }
                }
            }
            precondition(!report.checkRegistry(observed,closed:false))
            precondition(device.checkRegistry(observed,closed:false) && !device.checkRegistry(observed))
            precondition(RingReport.nextRound([observed,board],card:"B")==nil)
            observed["RingClosed"]=1
            precondition(device.checkRegistry(observed) && !device.checkRegistry(observed,closed:false))
            precondition(RingReport.nextRound([observed,board],card:"B")==1)
            precondition((RingReport.nextRound([observed,board],card:"B",seconds:5)==1)==timing)
            if timing {
                precondition(RingReport.nextRound([observed,board],card:"B",seconds:1)==nil)
            }
            for k in ["StreamClockSteps","StreamClockRatio"] {
                var wrong=observed
                wrong[k]! ^= 1
                precondition(!device.checkRegistry(wrong) && RingReport.closedRound(wrong,source:4)==nil)
            }
            precondition(RingReport.nextRound([observed,board],card:"A")==nil)
            for (k,mask) in [("RingFrontKey",65536),("RingFrontKey",1),("RingFrontOffset0",1),
                             ("RingFrontOffset1",1),("StreamCompleted",1),("ProbeVersion",1),
                             ("AnalogRangeMV",1),("RingFrontReadyPolls",1),("AnalogBandwidthMHz",1)] {
                var changed=observed
                changed[k,default:0] ^= mask
                precondition(!device.checkRegistry(changed))
                cases+=1
            }
            precondition(RingReport.nextRound([board,board],card:"A")==1)
            precondition(RingReport.nextRound([board,board],card:"B")==nil)
            for tag in [1,127,128,168,208,209,65535] {
                var broken=fields
                broken["RingFrontKey"]=(data[0]&0xffff)|(tag<<16)
                report.front=front(broken)
                precondition(!report.validPrior && !front(broken).valid(version:124))
                if ![128,208].contains(tag) {precondition(!report.identityOK)}
                cases+=1
            }
            for k in fields.keys {
                var broken=fields
                broken.removeValue(forKey:k)
                report.front=front(broken)
                precondition(!report.identityOK)
                broken[k]=Int.max
                report.front=front(broken)
                precondition(!report.identityOK)
                cases+=2
            }
            report.front=nil
            precondition(!report.identityOK && !report.validPrior)
            for k in ["AnalogReady","CalMatched","TrimBefore","TrimReady","TrimWrites","AnalogBandwidthMHz"] {
                var wrong=board
                wrong[k]=0
                precondition(RingReport.nextRound([board,wrong],card:"A")==nil)
                cases+=1
            }
            board["ManualSource"]=1
            precondition(RingReport.nextRound([board,board],card:"A")==nil)
            board.removeValue(forKey:"ManualSource")
            board.merge(fields){_,x in x}
            precondition(RingReport.nextRound([board,board],card:"A")==nil)
        }
        print("Conditioned ring, thirteen archives and",cases,"damaged observations rejected")
    }
}
