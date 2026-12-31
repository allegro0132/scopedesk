import Foundation
import CryptoKit

/// Deep records at every divided rate and trigger position. The receipts come from the driver's
/// own code on a card simulated in time, with a clock that drifts.
enum DeepRateTests {
    static func reject(_ label:String,line:Int=#line,_ body:()throws->Void) {
        do {try body()} catch {return}
        fatalError("line \(line) accepted \(label)")
    }

    /// Samples before the trigger, worked out apart from the settings.
    static func place(_ points:Int,_ at:Int)->Int {
        let ticks=points/16
        return 16*min(ticks-256,max(256,(2*ticks*at+1000)/2000))
    }
    private static func low(_ word:inout UInt64,_ n:Int) {word=(word & ~0xffffffff) | UInt64(n)}

    /// What the driver publishes for this arm. One wrong value must fail.
    static func registry(_ f:LiveRefFrame)->[String:Int] {
        let h=f.header,s=f.settings
        return ["LiveRefDivisor":s.io.divider,"LiveRefPoolArms":1,"LiveRefPoolReads":f.hit ? 2:0,"LiveRefPoolReuse":0,
                "LiveRefSeekWaits":0,"LiveRefConfirmWaits":0,"LiveRefLastRead":0,"LiveRefLastAt":0,"LiveRefDiscarded":0,
                "LiveRefSeekPolls":0,"LiveRefLastMasterUS":0,"LiveRefInitialRaw":Int(h[24]),
                "LiveRefInitialRecords":Int(h[25]&0xffffffff),"LiveRefClearedRecord":0,"LiveRefSlots":1,"LiveRefPartial":0,
                "LiveRefHoldoffTicks":0,"LiveRefStepCount":0,"LiveRefSecondTestUS":0,"LiveRefSecondBiasUS":0,
                "LiveRefSecondProgress":0,"LiveRefProtocol":Int(PXIeLiveRefVersion),"LiveRefEpoch":41,"RollingRound":41,
                "LiveRefPosition":s.quarter*25,"LiveRefPermille":s.permille,
                "LiveRefPreTicks":place(s.residentPoints,s.position)/16*s.io.divider,
                "LiveRefPostTicks":(s.residentPoints-place(s.residentPoints,s.position))/16*s.io.divider,"LiveRefInFlight":0,"LiveRefFrontReleased":1,
                "LiveRefBatch":1,"LiveRefAbandoned":0,"LiveRefBatchFirst":1,"LiveRefLeaseFirst":1,"LiveRefVerifiedThrough":1,
                "LiveRefOrder":f.hit ? 23754:0,"LiveRefWindow":2,"LiveRefIndex":0,"LiveRefPlan":0,"LiveRefEventOK":f.hit ? 1:0,
                "LiveRefRecordOK":f.hit ? 1:0,"LiveRefSlotOK":f.hit ? 1:0,"LiveRefRecords":f.hit ? 1:0,"LiveRefReady":1,
                "LiveRefOrdinal":1,"LiveRefKey":Int(h[2]&0xffff),"LiveRefTest":0,"LiveRefHold":1,
                "LiveRefCancelled":f.cancelled ? 1:0,"LiveRefState":Int(h[7]&0xffffffff),"LiveRefReference":Int(f.reference),
                "LiveRefElapsed":f.waitUS,"LiveRefTransfers":0,"LiveRefTimestampBytes":f.hit ? 40:0,"LiveRefStage":8,
                "LiveRefFailure":0,"LiveRefRetained":0,"LiveRefRestored":1,"PCICommand":0]
    }

    /// ADC codes of one group by physical address. The two inputs never
    /// overlap in value, so a wrong sample order cannot go unnoticed.
    static func code(_ group:Int,_ odd:Int,_ input:Int)->Int {
        let mark=((group>>14)^(group>>20))&63
        return input==0 ? 100+((2*group+odd)&63 ^ mark):-300-((group>>3&63) ^ mark)-odd
    }
    static func word(_ group:Int,_ divider:Int)->UInt64 {
        // Divided records alternate the inputs: CH0[n] CH1[n] CH0[n+1] CH1[n+1].
        (divider==1 ? [code(group,0,0),code(group,1,0),code(group,0,1),code(group,1,1)]:
                      [code(group,0,0),code(group,0,1),code(group,1,0),code(group,1,1)]).enumerated().reduce(0) {
            $0 | UInt64(UInt16(bitPattern:Int16($1.element<<6)))<<(16*UInt64($1.offset))
        }
    }
    static func external(_ folder:URL)throws->Bool {
        let tool=Process()
        tool.executableURL=URL(fileURLWithPath:"/usr/bin/python3")
        tool.arguments=["-B","tools/verify_deep_buffer.py",folder.path]
        tool.standardOutput=FileHandle.nullDevice
        tool.standardError=FileHandle.nullDevice
        try tool.run()
        tool.waitUntilExit()
        return tool.terminationStatus==0
    }
    static func open(_ folder:URL)throws->DeepBuffer.Capture {
        try DeepBuffer.reopen(folder,port:9,cancelled:{false},progress:{_ in})
    }

    /// Read back, save, reopen and look at one complete divided record.
    static func readout(_ file:FullRecordInput,_ arm:LiveRefFrame,table:CalibrationReport,root:URL)throws {
        let s=arm.settings,d=s.io.divider,points=s.residentPoints,at=s.position,before=place(points,at)
        let memory=try DeepBuffer.collect(arm,table:table,epoch:41,cancelled:{false},progress:{_ in}) {token in
            var page=try file.read(PXIeDeepHeaderWords*8)
            let h=FullAnalogAudit.words(page,0,16)
            precondition(h[2]==token)
            let origin=Int(h[3]&0xffffffff)/8
            page.append([UInt64]((0..<DeepBuffer.window/8).map {word((origin+$0)%(points/2),d)}).withUnsafeBytes {Data($0)})
            return (h,page)
        } commit:{_ in FullAnalogAudit.words(try file.read(128),0,16)}
        let folder=try memory.save(in:root),record=try open(folder)
        defer {try? FileManager.default.removeItem(at:folder)}
        let m=record.receipt,rate=2.5e9/Double(d)
        precondition(m.format=="ScopeDesk.DeepBuffer.\(at==500 ? 3:4)" && m.divider==(d==1 ? nil:d) && abs(Double(m.sampleRateHz)-rate)<=0.5)
        precondition(m.layout.hasSuffix(d==1 ? "CH0[n,n+1] CH1[n,n+1]":"CH0[n] CH1[n] CH0[n+1] CH1[n+1]") && m.pointsPerChannel==points)
        precondition(abs(record.triggerSample-Double(before))<=132 && record.points==points && m.pretriggerPercent==Double(at)/10)
        for capture in [memory,record] {
            for first in [0,2,points/2-DeepBuffer.detail/2,min(max(0,before-DeepBuffer.detail/2),points-DeepBuffer.detail),points-DeepBuffer.detail] {
                let f=try capture.frame(first:first)
                precondition(f.settings.io.divider==d && f.settings.io.sampleNS==0.4*Double(d) && f.settings.position==at)
                precondition(abs(f.zero+Double(first)-capture.triggerSample)<0.001)
                for i in stride(from:0,to:DeepBuffer.detail,by:997) {
                    let group=(m.physicalStartByte/8+(first+i)/2)%(points/2)
                    for ch in 0...1 {
                        let mv=Double(code(group,(first+i)%2,ch))*f.scales[ch].mvPerCode+f.scales[ch].zeroMV
                        precondition(abs(f.value(i,input:ch)-mv)<1e-9)
                    }
                }
                let plot=try LiveRefDisplay(f,enabled:false).canvasFrame()
                precondition(plot.count==DeepBuffer.detail && abs(plot.intervalS!*rate-1)<1e-9 &&
                             plot.channels==(d==1 ? ScopeFrame.pairNames:ScopeFrame.streamPairLabels(d)) &&
                             plot.metadata.details["onboardSamplesPerInput"]==String(points))
            }
            // Tiles of a wide view, both stored and computed from the codes.
            for width in [2,16,DeepBuffer.tileWidth(points),4*DeepBuffer.tileWidth(points)] {
                let from=(points/2/width-3)*width,tiles=try capture.summary(from..<(from+6*width),width:width)
                for (k,tile) in tiles.enumerated() {
                    let all=(0...1).map {ch in (0..<width).map {i in
                        code((m.physicalStartByte/8+(from+k*width+i)/2)%(points/2),i%2,ch)}}
                    precondition(Int(tile.lo0)==all[0].min() && Int(tile.hi0)==all[0].max() &&
                                 Int(tile.lo1)==all[1].min() && Int(tile.hi1)==all[1].max())
                    precondition(Int(tile.first0)==all[0][0] && Int(tile.first1)==all[1][0])
                    precondition(Int(tile.sum0)==all[0].reduce(0,+) && Int(tile.sum1)==all[1].reduce(0,+))
                }
            }
            // Every bin sees the range of its own input only.
            for bin in capture.envelope {
                let a=bin.bounds(0),b=bin.bounds(1)
                precondition(a.0>=100 && a.1<164 && b.0 > -365 && b.1 <= -300 && a.0<a.1 && b.0<b.1)
            }
        }
        let accepted=try external(folder)
        precondition(accepted)
        // A manifest that tells another story, with its checksum corrected.
        let target=folder.appendingPathComponent("capture.json"),proof=folder.appendingPathComponent("evidence.json")
        let manifest=try Data(contentsOf:target),evidence=try Data(contentsOf:proof)
        let wrong=d==50 ? 40:50
        // The rest of the free positions need only one of each check.
        guard at==500 || (at==333 && d != 2500) else {return}
        let edits:[(String,(inout [String:Any])->Void)]=at==500 ? [
            ("another rate",{$0["divider"]=wrong;$0["sampleRateHz"]=DeepBuffer.sampleRate(wrong)}),
            ("the wrong frequency",{$0["sampleRateHz"]=2500000000}),
            ("a full-rate record",{$0["divider"]=nil;$0["sampleRateHz"]=2500000000;$0["format"]="ScopeDesk.DeepBuffer.2"
                                   $0["layout"]=DeepBuffer.layout(1)}),
            ("a divider in version 2",{$0["format"]="ScopeDesk.DeepBuffer.2"}),
            ("the full-rate order",{$0["layout"]=DeepBuffer.layout(1)}),
            ("an impossible ratio",{$0["divider"]=51;$0["sampleRateHz"]=DeepBuffer.sampleRate(51)}),
            ("no ratio",{$0["divider"]=nil}),("ratio one",{$0["divider"]=1;$0["sampleRateHz"]=2500000000}),
            ("the newer version",{$0["format"]="ScopeDesk.DeepBuffer.4"}),
            ("another position",{$0["pretriggerPercent"]=25;$0["format"]="ScopeDesk.DeepBuffer.4"})
        ]:[
            ("the middle",{$0["pretriggerPercent"]=50}),
            ("the middle in the old version",{$0["pretriggerPercent"]=50;$0["format"]="ScopeDesk.DeepBuffer.\(d==1 ? 2:3)"}),
            ("a place in the old version",{$0["format"]="ScopeDesk.DeepBuffer.\(d==1 ? 2:3)"}),
            ("another place",{$0["pretriggerPercent"]=33.6}),("a finer place",{$0["pretriggerPercent"]=33.35}),
            ("a preset place",{$0["pretriggerPercent"]=25}),("a place before the record",{$0["pretriggerPercent"]=(-0.1)}),
            ("a place after the record",{$0["pretriggerPercent"]=1e300}),("no place",{$0["pretriggerPercent"]=nil}),
            ("ratio one",{$0["divider"]=1;$0["sampleRateHz"]=2500000000}),
            ("another rate",{$0["divider"]=wrong;$0["sampleRateHz"]=DeepBuffer.sampleRate(wrong)})
        ]
        for (label,edit) in edits {
            var json=try JSONSerialization.jsonObject(with:manifest) as! [String:Any]
            edit(&json)
            let changed=try JSONSerialization.data(withJSONObject:json,options:[.sortedKeys])
            var seal=try JSONSerialization.jsonObject(with:evidence) as! [String:Any]
            seal["manifestSHA256"]=DeepBuffer.hex(SHA256.hash(data:changed))
            try changed.write(to:target)
            try JSONSerialization.data(withJSONObject:seal).write(to:proof)
            reject("a file with \(label)") {_=try open(folder)}
            let passed=try external(folder)
            precondition(!passed,"the external check accepted a file with \(label)")
        }
        try manifest.write(to:target)
        try evidence.write(to:proof)
        _=try open(folder)
    }

    static func timing(_ base:LiveRefSettings) {
        var s=base
        s.io.divider=50
        s.residentPoints=1<<28     // 2.684 s on each side
        func at(_ state:UInt64,_ ms:UInt64,_ us:UInt64)->DeepBuffer.Timing? {
            DeepBuffer.Timing(state<<60|ms<<32|us,s)
        }
        let a=at(3,0,1_000_000)!,b=at(5,2684,4_684_000)!,c=at(6,4000,5_500_000)!
        precondition(a.phase == .filling && a.seconds==1 && abs(a.duration-2.684355)<1e-5)
        precondition(b.phase == .waiting && abs(b.seconds-2)<1e-9 && b.duration==4)
        precondition(c.phase == .recording && abs(c.seconds-1.5)<1e-9 && c.duration==a.duration)
        precondition(at(6,4000,60_000_000)!.seconds==c.duration && at(5,2684,2_000_000)!.seconds==0)
        precondition(at(0,0,0)==nil && at(10,0,7_000_000)==nil && at(14,1,2)==nil)
        // Each phase has its own length once the trigger is off center.
        s.position=100
        let early=at(3,0,60_000_000)!,open=at(5,537,1_000_000)!,late=at(6,4000,60_000_000)!
        precondition(abs(early.duration-0.536871)<1e-5 && open.duration==4 && abs(late.duration-4.831838)<1e-5)
    }

    static func run(_ file:FullRecordInput,base:LiveRefSettings,front:StreamFrontPlan,table:CalibrationReport,root:URL)throws {
        timing(base)
        let count=Int(FullAnalogAudit.words(try file.read(8),0,1)[0])
        var complete=0,hits=0,quiet=0,stopped=[Int:Int](),refused=0,slowest=0.0
        for _ in 0..<count {
            let head=FullAnalogAudit.words(try file.read(40),0,5),divider=Int(head[0]),points=Int(head[1]),stop=head[2]==1
            let at=Int(head[4]),before=place(points,at)
            var s=base
            s.io.divider=divider
            s.residentPoints=points
            s.position=at
            precondition(s.isDeepArm && s.deepPaced==(divider>1) && s.residentBefore==before)
            let preset=at%250==0 && at%1000 != 0,upper=preset ? (divider==1 ? 0:0x52460000|divider):0x58000000|at<<12|divider
            precondition(s.deepRoute==(upper==0 && points==DeepBuffer.points ? nil:UInt64(upper)<<32|UInt64(points)))
            let sealed=try file.read(34*8),decoder=try LiveRefDecoder(s,front:front)
            func arm(_ page:Data,_ d:LiveRefDecoder,stop:Bool)throws->LiveRefFrame {
                try d.deepArm(FullAnalogAudit.words(page,0,16),page,ordinal:1,prior:0,stopRequested:stop)
            }
            func changed(_ body:(inout [UInt64])->Void)->Data {
                var words=FullAnalogAudit.words(sealed,0,34)
                body(&words)
                return words.withUnsafeBytes {Data($0)}
            }
            let f=try arm(sealed,decoder,stop:stop),state=Int(f.header[7]&0xffffffff)
            // Microseconds before and after REF.
            let fill=Double(before)*0.4e-3*Double(divider),tail=Double(points-before)*0.4e-3*Double(divider)
            precondition(abs(Double(s.deepFillUS)-fill)<=1 && abs(Double(s.deepTailUS)-tail)<=1 &&
                         s.deepDeadlineUS==(divider==1 ? 4_000_000-s.deepTailUS:s.deepFillUS+4_000_000))
            if f.hit {
                let t=f.timing!
                // The edge can fall up to one tick before REF, so it can round down to the previous group.
                precondition(!f.cancelled && state==10 && t.divisor==divider && t.referenceGroup>=before/2-1)
                precondition(Double(f.waitUS)>=(fill+tail)*0.999 && f.waitUS<s.deepDeadlineUS+s.deepGraceUS)
                precondition(f.timing!.hasFineTime && f.settings.io.sampleNS==0.4*Double(divider))
                slowest=max(slowest,Double(f.waitUS)*1e-6)
                hits+=1
            } else if f.cancelled {
                precondition(stop && [3,5,6].contains(state))
                stopped[state,default:0]+=1
                reject("a stop that nobody requested") {_=try arm(sealed,decoder,stop:false)}
            } else {
                precondition(!stop && state==5 && f.waitUS>=s.deepDeadlineUS)
                quiet+=1
                reject("a window that closed early") {
                    _=try arm(changed {low(&$0[4],s.deepDeadlineUS-1)},decoder,stop:false)
                }
            }
            // The rate and the depth are part of the request.
            for (d,n) in [(divider==1 ? 15:1,points),(divider==50 ? 40:50,points),(divider,points==1<<18 ? 1<<19:points/2)] {
                var other=s
                other.io.divider=d
                other.residentPoints=n
                let receiver=try LiveRefDecoder(other,front:front)
                guard f.hit || d != divider else {continue}
                reject("rate \(divider) as \(d), \(points) as \(n)") {_=try arm(sealed,receiver,stop:stop)}
                refused+=1
            }
            // So is the position, to within the slack of the stopped ring.
            for other in [0,100,250,500,750,900,1000] where f.hit && abs(place(points,other)-before)>400 {
                var wrong=s
                wrong.position=other
                let receiver=try LiveRefDecoder(wrong,front:front)
                reject("position \(at) as \(other)") {_=try arm(sealed,receiver,stop:stop)}
                refused+=1
            }
            let damaged:[(inout [UInt64])->Void]=f.hit ?
                [{$0[23]^=1},{$0[23]^=1<<25},{$0[3]*=2},{$0[16]+=UInt64(9*divider)},{$0[15]+=1},{$0[20]+=9},{$0[20]-=9},{$0[32]+=64},{$0[33]+=1},{$0[7]^=1},
                 {$0[21]=1},{low(&$0[4],s.deepDeadlineUS+s.deepGraceUS)}]:
                [{$0[23]^=1},{$0[3]=1},{low(&$0[7],10)},{low(&$0[7],state==5 ? 6:5)},
                 {$0[8]|=1<<(32+10)},{$0[8]|=1<<(32+14)},{$0[32]=64},{$0[15]=9}]
            for (i,change) in damaged.enumerated() {
                reject("damage \(i) at rate \(divider), state \(state)") {_=try arm(changed(change),decoder,stop:stop)}
                refused+=1
            }
            let row=registry(f)
            precondition(f.verified(row,epoch:41) && !f.verified(row,epoch:42))
            for key in ["LiveRefDivisor","LiveRefState","LiveRefPosition","LiveRefPermille","LiveRefPreTicks","LiveRefPostTicks","LiveRefCancelled","LiveRefElapsed"]
                where key != "LiveRefDivisor" || divider>1 {
                var bad=row
                bad[key]!+=1
                precondition(!f.verified(bad,epoch:41))
            }
            if head[3]==1 {try readout(file,f,table:table,root:root);complete+=1}
        }
        precondition(stopped[3]==18 && stopped[5]==16 && stopped[6]==20 && quiet==68 && hits==104 && complete==22)
        print("Deep Buffer rates: \(hits) records at 16 divided rates and seven positions up to \(Int(slowest)) s, \(quiet) quiet windows, stops while filling, waiting and recording, \(refused) damaged or mismatched receipts refused, \(complete) records saved, reopened and checked externally")
    }
}
