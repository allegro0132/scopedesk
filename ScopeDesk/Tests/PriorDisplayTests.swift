import Foundation

extension LiveReferenceTests {
    // Synthetic frames for the display only. No I/O or persisted calibration.
    static func priorDisplay(_ id:FleetBinding)throws {
        var seed:UInt32=325
        func noise()->Double {
            seed=seed &* 1664525 &+ 1013904223
            return Double(seed>>8)/16777216-0.5
        }
        let hash=String(repeating:"a",count:64)
        enum Fault:CaseIterable {
            case binding,source,level,previousTick,shortHeader,externalClock,priorLease
        }
        func make(_ i:Int,_ pair:Bool=false,delay:UInt64=0,frequency:Double=0.08014,
                  high:Bool=false,level:Double=2.6,oddSpur:Bool=false,fault:Fault?=nil,renewed:Bool=false)throws ->LiveRefFrame {
            let rebound=FleetBinding(switchID:id.switchID,controller:id.controller,port:id.port,
                                     registryID:id.registryID,serviceID:id.serviceID+10,bdf:id.bdf)
            let source=fault == .binding ? rebound:id
            var s=LiveRefSettings(id:source,input:0,rising:true,steps:0,points:16384,hold:true,batch:true,
                                  quarter:2,dual:pair)
            s.io.source = fault == .source ? .pfi1:.pfi0
            if fault == .externalClock {
                s.io.source = .local
                s.io.clockInput=ClockCheck.Request(.clk10,10_000_000)!
            }
            var data=Data(count:s.points*4)
            let phase=noise()*6
            data.withUnsafeMutableBytes { (p:UnsafeMutableRawBufferPointer) in
                for k in 0..<(s.points/2) {
                    for lane in 0...1 {
                        let t=Double(k)+(lane==0 ? -0.014:0.514)
                        let gain=lane==0 ? 0.964:1.036
                        let tone=cos(phase+t*2*Double.pi*frequency)*gain*level
                        let spur=oddSpur && lane==1 ? 1.55*cos(Double(k)*1.6):0
                        let v=high && k==4 ? 511:Int((tone+spur+2.3*(noise()+noise())).rounded())
                        p.storeBytes(of:(Int16(v)<<6).littleEndian,toByteOffset:8*k+2*lane,as:Int16.self)
                    }
                }
            }
            let start=UInt64(i)*12_000+delay
            var trailer=PXIeLiveRefTrailer()
            trailer.firstOrdinal=1;trailer.ordinal=UInt32(i)
            trailer.leaseBeganUS=1;trailer.leaseFirst=1
            trailer.beganUS=start;trailer.armedUS=start+1_000;trailer.observedUS=start+3_000
            trailer.capturedUS=start+4_000;trailer.readUS=start+6_000;trailer.publishedUS=start+7_000
            if fault == .priorLease {
                trailer.renewalOffered=1
            }
            if renewed {trailer.leaseFirst=UInt32(i);trailer.leaseBeganUS=start}
            let cycle=try LiveRefCycle(trailer,first:1,ordinal:i)
            let tick=1_875_000*UInt64(i)
            let timing=AnalogTiming(digitalStart:tick-512,reference:tick)!
            var header=[UInt64](repeating:0,count:s.headerWords)
            header[4]=2000;header[14]=tick-1_875_000;header[15]=tick
            header[25]=pair ? 1<<32:0
            if fault == .shortHeader {header.removeLast()}
            if fault == .previousTick {header[14]+=1}
            let lead=AnalogTiming(digitalStart:tick-4000,reference:tick-3000)!
            let prefix=LiveRefPair(timing:lead,restartTicks:3000,idleTicks:1000,spacingNS:19200,bytes:data)
            let scales=(0...1).map { j in
                CenteredLevels.Scale(input:j,columns:[j*2,j*2+1],offsetDAC:0x8000,mvPerCode:1,zeroMV:0)
            }
            return LiveRefFrame(settings:s,ordinal:i,scales:scales,activeMV:fault == .level ? 1:0,rearmMV:0,timing:timing,
                                header:header,bytes:data,cycle:cycle,pair:pair ? prefix:nil,
                                segment:pair ? 1:0,tableSHA256:hash)
        }
        var singles=0,added=0,validated=false
        for _ in 0..<48 {
            let a=try make(1),b=try make(2),c=try make(3)
            var history=LiveRefHistory()
            for frame in [a,b,c] {try history.append(frame,seconds:Double(frame.ordinal))}
            let prior=history.training(for:c)
            precondition(prior.map(\.id)==[1,2] && history.training(for:b).isEmpty)
            precondition(LiveRefDisplay.compatible(prior,c))
            let direct=try LiveRefDisplay(c,enabled:true)
            let combined=try LiveRefDisplay(c,enabled:true,prior:prior)
            precondition(combined.tracks[1].fit==nil && !combined.tracks[1].usedPrevious)
            precondition(direct.tracks[0].raw==combined.tracks[0].raw && combined.frame.bytes==c.bytes)
            if direct.tracks[0].fit != nil {
                precondition(!combined.tracks[0].usedPrevious && direct.tracks[0].fit==combined.tracks[0].fit)
                singles+=1
            } else if combined.tracks[0].usedPrevious {
                added+=1
                let track=combined.tracks[0]
                precondition(track.fit!.reductionDB>3 && track.fit!.tested==c.points/2-80)
                precondition(track.mv.indices==80..<(c.points-80) && track.dc==nil)
                if !validated {
                    let lines=combined.csv().split(separator:"\n")
                    precondition(lines[0]=="time_ns,CH0_mV,CH1_mV,CH0_interleave_prior2_mV")
                    precondition(lines.count==c.points+1 && lines[1].hasSuffix(",") && lines.last!.hasSuffix(","))
                    let disabled=try LiveRefDisplay(c,enabled:false,prior:prior)
                    precondition(!disabled.tracks[0].usedPrevious && disabled.tracks[0].fit==nil)
                    // One unrelated carrier, one clipped point, or a fresh
                    // binding must never supply a coefficient.
                    for old in [try make(1,frequency:0.13),try make(1,high:true),try make(1,level:14),
                                try make(1,oddSpur:true)] {
                        let view=try LiveRefDisplay(c,enabled:true,prior:[old,b])
                        precondition(!view.tracks[0].usedPrevious && view.tracks[0].fit==nil)
                    }
                    validated=true
                }
            }
        }
        precondition(added>0 && singles>0 && validated)
        let a=try make(1,true),b=try make(2,true),c=try make(3,true)
        var h=LiveRefHistory()
        for frame in [a,b,c] {try h.append(frame,seconds:Double(frame.ordinal))}
        for chosen in [c.firstFrame!,c] {
            let prior=h.training(for:chosen)
            precondition(prior.map(\.segment)==[chosen.segment,chosen.segment])
            precondition(LiveRefDisplay.compatible(prior,chosen))
        }
        let stale=try make(3,true,delay:1_000_000)
        precondition(!LiveRefDisplay.compatible([a,b],stale))
        for wrong in [[a],[b,a],[a,a],[a,b.firstFrame!],[a,c]] {
            precondition(!LiveRefDisplay.compatible(wrong,c))
        }
        for fault in Fault.allCases {
            let broken=try make(2,true,fault:fault)
            precondition(!LiveRefDisplay.compatible([a,broken],c))
        }
        let retiring=try make(2,true,fault:.priorLease),restarted=try make(3,true,renewed:true)
        precondition(restarted.cycle!.gap(after:retiring.cycle!) != nil)
        precondition(!LiveRefDisplay.compatible([a,retiring],restarted))
        let ext=try (1...3).map {try make($0,true,fault:.externalClock)}
        precondition(!LiveRefDisplay.compatible(Array(ext.prefix(2)),ext[2]))
        for malformed in [String(repeating:"X",count:64),"",String(hash.dropLast())] {
            var invalid=[a,b,c]
            for i in invalid.indices {invalid[i].tableSHA256=malformed}
            precondition(!LiveRefDisplay.compatible(Array(invalid.prefix(2)),invalid[2]))
        }
        var bad=b
        bad.cycle=nil
        precondition(!LiveRefDisplay.compatible([a,bad],c))
        bad=b;bad.tableSHA256=String(repeating:"b",count:64)
        precondition(!LiveRefDisplay.compatible([a,bad],c))
        print("Live weak clocks: \(singles) independent and \(added) prior-frame fits, both segment slots, stale and mismatched data passed")
    }
}
