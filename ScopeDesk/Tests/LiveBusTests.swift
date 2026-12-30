import Foundation

extension LiveReferenceTests {
    static func liveBus(_ file:FullRecordInput,_ id:FleetBinding,_ profile:StreamFrontPlan)throws {
        let second=FleetBinding(switchID:id.switchID,controller:id.controller,port:11,registryID:457,
                                serviceID:274,bdf:"36:0:0")
        let source=LiveRefSettings(id:id,input:1,rising:false,steps:16,points:4096,hold:true,batch:true,quarter:2)
        let pair=try LiveBusPlan(source,listener:second)
        precondition((try? LiveBusPlan(source,listener:id))==nil)
        var changed=source
        changed.io.event = .reference
        precondition((try? LiveBusPlan(changed,listener:second))==nil)
        for mode in [0,3,7,8,11] {
            let met=FullAnalogAudit.words(try file.read(32),0,4)
            precondition(met[0]==UInt64(mode))
            let stamp=try file.read(64).withUnsafeBytes {$0.loadUnaligned(as:PXIeLiveBusStamp.self)}
            let listener=mode==0 || mode==8, hit=mode<8, step=mode==7
            // The C++ fixture has one synthetic calibration table.
            var setup=listener ? (try LiveBusPlan(LiveRefSettings(id:second,input:1,rising:false,steps:16,
                        points:4096,hold:true,batch:true,quarter:2),listener:id)).listener : pair.source
            setup.diagnostic=step;setup.hold = !step
            let decoder=try LiveRefDecoder(setup,front:profile)
            let data=try file.read(256+(hit ? 4096*4:0))
            let v=FullAnalogAudit.words(data,0,32)
            var t=PXIeLiveRefTrailer()
            t.firstOrdinal=1;t.leaseFirst=1;t.ordinal=1
            t.beganUS=100;t.leaseBeganUS=100
            t.armedUS=met[1];t.readyDelayUS=UInt32(met[2]);t.diagnosticBiasUS=UInt32(met[3])
            t.observedUS=t.armedUS+(v[4]&0xffffffff)-(v[28]&0xffffffff)
            t.capturedUS=max(t.observedUS+2000,stamp.releasedUS+2000)
            t.readUS=t.capturedUS+(hit ? 6000:0);t.publishedUS=t.readUS+100
            let cycle=try LiveRefCycle(t,first:1,ordinal:1)
            let f=try decoder.decode(Array(v.prefix(16)),data,ordinal:1,prior:0,cycle:cycle)
            let proof=try LiveBusReceipt(stamp,frame:f)
            precondition(proof.ordinal==1 && proof.code==setup.io.key && f.hit==hit)
            for damage in 0..<8 {
                var bad=stamp
                switch damage {
                case 0:bad.reserved=1
                case 1:bad.code ^= 0x100
                case 2:bad.readyOrdinal+=1
                case 3:bad.idleChecks+=1
                case 4:bad.enableRead=77
                case 5:bad.peerReadyUS=UInt64.max
                case 6:bad.counter=12345
                default:bad.releasedUS=UInt64.max
                }
                precondition((try? LiveBusReceipt(bad,frame:f))==nil)
            }
        }
        print("Live shared trigger: two pin roles, held events, quiet, step and 40 corrupted route proofs checked")
    }
}
