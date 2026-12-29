import Foundation

@main enum LiveReferenceTests {
    static func reject(_ body:() throws->Void, line:UInt=#line) {
        do {try body();fatalError("Accepted invalid Live REF at \(line)")} catch {}
    }
    static func testOrders(_ row:LiveRefFrame,decoder:LiveRefDecoder,data:Data) throws {
        let raw=Array(row.header[16...20]),reply=Array(row.header.prefix(16))
        var count=0,accepted=0
        func exercise(_ prefix:[UInt64],_ left:[UInt64]) throws {
            if !left.isEmpty {
                for i in left.indices {
                    var others=left
                    let next=others.remove(at:i)
                    try exercise(prefix+[next],others)
                }
                return
            }
            count+=1
            var page=data
            prefix.map(\.littleEndian).withUnsafeBytes {page.replaceSubrange(128..<168,with:$0)}
            func check() throws -> LiveRefFrame {
                try decoder.decode(reply,page,ordinal:row.ordinal,prior:row.header[14])
            }
            if prefix[0]==raw[0] && prefix[4]==raw[4] {
                let result=try check()
                precondition(result.reference==row.reference && result.zero==row.zero)
                precondition(result.header[16...20].elementsEqual(prefix))
                accepted+=1
            } else {reject {_=try check()}}
        }
        try exercise([],raw)
        precondition(count==120 && accepted==6)
    }
    static func main() throws {
        let file=try FullRecordInput(URL(fileURLWithPath:CommandLine.arguments[1]))
        let head=try file.read(16*8+28672+16*8+16*8+PXIeAnalogBytes)
        var cursor=0
        func words(_ n:Int)->[UInt64] {
            defer {cursor+=n*8}
            return FullAnalogAudit.words(head,cursor,n)
        }
        let table=try CalibrationReport(card:"A",entry:456,meta:words(16)) {_,n in words(n/8)}
        let p=TomicProfile(table,card:"A",registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:p,meta:words(16))
        let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20)!
        let front=try AnalogReport(test:.front,profile:p.qualified(preset)!,meta:words(16),words:words(PXIeAnalogBytes/8))
        let config=StreamFrontPlan(binding:273,table:table,trim:trim,front:front)
        let id=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        var board=FleetDevice(id:id,state:.ready,referenceLocked:true,canReset:true,detail:"",version:309)
        let owner=FleetCoordinator()
        reject {_=try owner.begin(.liveReference,on:id,inventory:[board])}
        board.liveRefAvailable=true
        let lease=try owner.begin(.liveReference,on:id,inventory:[board])
        reject {_=try owner.begin(.reset,on:id,inventory:[board])}
        reject {_=try owner.begin(.liveReference,on:id,inventory:[board])}
        owner.retire([id.serviceID],known:[id])
        precondition(lease.cancelled(id))
        owner.finish(lease)
        var ordinal=0,prior:UInt64=0,hits=0
        for points in LiveRefSettings.sizes {
            for input in 0...1 {
                for step in 0..<5 {
                    let rising=step==4 ? input==0:step>=2
                    let hit=step==4 || step%2==1
                    let s=LiveRefSettings(id:id,input:input,rising:rising,steps:rising ? -16:16,points:points,diagnostic:step==4)
                    let decoder=try LiveRefDecoder(s,front:config)
                    let data=try file.read(PXIeLiveRefWords*8+(hit ? points*4:0))
                    let reply=FullAnalogAudit.words(data,0,16)
                    ordinal+=1
                    let row=try decoder.decode(reply,data,ordinal:ordinal,prior:prior)
                    if step==1 {
                        var set=LiveRefHistory()
                        try set.append(row,seconds:0.1)
                        var next=row
                        for n in 1...40 {
                            var proof=next.header
                            proof[14]=next.lastReference
                            next=LiveRefFrame(settings:row.settings,ordinal:row.ordinal+n,scales:row.scales,
                                activeMV:row.activeMV,rearmMV:row.rearmMV,timing:row.timing,header:proof,bytes:row.bytes)
                            try set.append(next,seconds:Double(n))
                        }
                        precondition(set.frames.count==32 && set.attempts==41 && set.hits==41)
                        precondition(set.frames[0].id==row.id+9 && set.frames.last?.id==next.id)
                        reject {try set.append(next,seconds:43)}
                    }
                    if step==4 {
                        var set=LiveRefHistory()
                        reject {try set.append(row,seconds:0.2)}
                    }
                    precondition(row.hit==hit && row.ordinal==ordinal && row.settings==s)
                    precondition(row.points==(hit ? points:0) && row.millivolts(1).count==row.points)
                    if hit {
                        hits+=1
                        if points==4096 && step==4 {try testOrders(row,decoder:decoder,data:data)}
                        precondition(row.timeNS(points/2) <= 0 && row.timeNS(points/2+2)>0)
                        precondition(row.reference>prior && row.reference==row.lastReference)
                        for i in 0...1 {
                            let x=row.millivolts(i),scale=row.scales[i]
                            for j in [0,1,points/2,points/2+1,points-1] {
                                let offset=PXIeLiveRefWords*8+8*(j/2)+4*i+2*(j%2)
                                let code=Int16(bitPattern:UInt16(data[offset])|UInt16(data[offset+1])<<8)>>6
                                precondition(x[j]==scale.mv(Int(code)))
                                precondition(row.value(j,input:i)==x[j])
                            }
                        }
                    } else {precondition(row.lastReference==prior && row.timing==nil)}
                    reject {_=try decoder.decode(reply,data,ordinal:ordinal+1,prior:prior)}
                    reject {_=try decoder.decode(reply,data,ordinal:ordinal,prior:prior+1)}
                    reject {_=try decoder.decode(reply,data.dropLast(),ordinal:ordinal,prior:prior)}
                    for offset in [0,8,16,24,40,48,56,64,80,88,112,120,135,143,151,159,167,184,208,216,240]+(hit ? [256,data.count-2]:[]) {
                        var bad=data
                        bad[offset]^=(128..<168).contains(offset) ? 0x20:1
                        reject({_ = try decoder.decode(FullAnalogAudit.words(bad,0,16),bad,ordinal:ordinal,prior:prior)},line:UInt(offset))
                    }
                    prior=row.lastReference
                }
            }
        }
        precondition(hits==18 && ordinal==30)
        var held=LiveRefSettings(id:id,input:1,rising:true,steps:-16,points:16384,hold:true)
        held.diagnostic=true
        reject {_=try held.request(ordinal+1)}
        held.diagnostic=false
        let decoder=try LiveRefDecoder(held,front:config)
        var monitor=LiveRefHistory()
        for mode in [1,2,3,5,6,8] {
            ordinal+=1
            let hit=[3,6,8].contains(mode)
            let data=try file.read(256+(hit ? held.points*4:0))
            let reply=FullAnalogAudit.words(data,0,16)
            let frame=try decoder.decode(reply,data,ordinal:ordinal,prior:prior,stopRequested:mode>1)
            precondition((frame.measuredAtRef != nil)==frame.hit)
            if mode<=2 {
                try monitor.append(frame,seconds:4.25+0.25*Double(mode-1))
                precondition(monitor.waits==1 && monitor.waitingRatio!>0.88 && monitor.waitingRatio!<0.95)
            } else {reject {try monitor.append(frame,seconds:8.0)}}
            precondition(frame.cancelled==(mode==2) && frame.hit==hit)
            if mode==1 {precondition(frame.header[13]>UInt32.max && frame.waitUS>=PXIeLiveRefHoldUS)}
            if mode==2 {
                precondition(frame.header[24]>UInt32.max && frame.waitUS<25000)
                reject {_=try decoder.decode(reply,data,ordinal:ordinal,prior:prior)}
            }
            if hit {precondition(frame.timing!.referenceGroup>Int(UInt32.max)/8)}
            if mode>=5 {
                precondition(frame.waitUS>=PXIeLiveRefHoldUS && !frame.cancelled)
                if hit {precondition(frame.timing!.referenceGroup>Int(UInt32.max))}
            }
            if frame.hit {hits+=1}
            prior=frame.lastReference
        }
        precondition(hits==21 && ordinal==36)
        print("Live REF held mode verified 64-bit cursor, early STOP, expiry and completed event during STOP")
        print("Live REF driver → desktop verified \(hits) triggers, \(ordinal-hits) quiet arms, 3 widths, stale and corrupt frames")
    }
}
