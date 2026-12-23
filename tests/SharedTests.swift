import Foundation

extension DirectTests {
    static func paired(_ directory:URL) throws {
        depthSchedule()
        try orderedDepth()
        let version=TopazClient.version
        let ids=["A":"0x123","B":"0x234"]
        func row() -> [UInt64] {
            readLine()!.split(separator:" ").map {UInt64($0)!}
        }
        func load(_ card:String) throws -> (ReferenceBurst,DMAEvents) {
            let id=ids[card]!
            let c=try ReferenceBurst(card:card,id:id,path:row(),control:row(),trace:row(),times:row(),eventDMA:true)
            let e=try DMAEvents(card:card,id:id,link:row(),details:row(),trace:row(),routed:true)
            return (c,e)
        }
        let normal=try load("B")
        let (a,ea)=try load("A")
        let (b,eb)=try load("B")
        let trial=ReferenceTrial(a,b,b.times[0],[],eb,ea,joint:true)
        var out=try DirectOutput(directory:directory,version:version,mode:.finite,pass:.first,ids:ids)
        reject {try out.add(ReferenceTrial(a,normal.0,b.times[0],[],normal.1,ea,joint:true))}
        try out.add(trial)
        reject {try out.add(trial)}
        reject {try out.finish(cached:false)}
        for (card,id) in [("A","0x123"),("B","0x234")] {
            for index in 1...2 {
                let link=row(),details=row(),data=row()
                let seek=index==1 ? 95991808:89591808
                func read(_ start:Int) throws -> DMAWave {
                    try DMAWave(card:card,id:id,link:link,details:details,record:index,routedSeek:start) { code in
                        let first=(code-(index-1)*256-64)*16
                        return Array(data[first..<first+16])
                    }
                }
                reject {try read(seek+128)}
                reject {try read(seek & 0x7fffff)}
                let w=try read(seek)
                precondition(w.verified && w.slotStartBytes==(index-1)*268435456)
                try out.add(w)
                reject {try out.add(w)}
            }
        }
        let manifest=try out.finish(cached:false)
        for key in ["A1","A2","B1","B2"] {
            let window=try DMAWindow.open(manifest,selection:key)
            let board=key.hasPrefix("A") ? 0:1, slot=key.hasSuffix("1") ? 0:1
            precondition(window.position?.divisor==1 && window.sharedIntervalDelta==0)
            precondition(window.inputBiasGroups==[[0,1],[2,3]] && window.values.count==8192)
            precondition(window.summary.sharedTriggerVerified==true && !window.summary.synchronizationVerified)
            for (n,code) in window.values.enumerated() {
                let group=n/4+window.position!.discardBefore
                let expected=(group*13+(n%4)*17+slot*31+board*41)%1024
                precondition(Int(code)==(expected>=512 ? expected-1024 : expected))
            }
        }
        let data=try Data(contentsOf:manifest)
        let recalled=ReferenceTrial(a,b,b.times[0],[],eb,ea,joint:true)
        let equivalent=try DepthRequest.sameTrial(recalled,manifest:data)
        precondition(equivalent)
        var clone=try JSONSerialization.jsonObject(with:data) as! [String:Any]
        func checkSource(_ source:String,_ expected:Bool) throws {
            clone["source"]=source
            let same=try DepthRequest.sameTrial(recalled,manifest:JSONSerialization.data(withJSONObject:clone))
            precondition(same==expected)
        }
        try checkSource("device",false)
        try checkSource("driverCache",true)
        var pair=clone["sharedReference"] as! [String:Any]
        pair["verified"]=1
        clone["sharedReference"]=pair
        try checkSource("directDMA",false)
        func damage(_ path:[String],_ value:Any) throws {
            func replace(_ original:Any,_ keys:ArraySlice<String>) -> Any {
                guard let first=keys.first else {return value}
                var dict=original as! [String:Any]
                dict[first]=replace(dict[first]!,keys.dropFirst())
                return dict
            }
            let bad=replace(try JSONSerialization.jsonObject(with:data),path[...])
            let badData=try JSONSerialization.data(withJSONObject:bad)
            if path.first=="sharedReference" {
                let same=try DepthRequest.sameTrial(recalled,manifest:badData)
                precondition(!same)
            }
            try badData.write(to:manifest)
            reject {try DMAWindow.open(manifest)}
        }
        try damage(["sharedReference","timing","intervalTicksB"],0)
        try damage(["sharedReference","pair","b","card"],"A")
        try damage(["sharedReference","pair","a","times"],[1])
        try damage(["sharedReference","receiverEvents","events"],[])
        try damage(["sharedReference","sourceEvents","dma","engineStopped"],false)
        try damage(["sharedReference","sourceWindows"],[])
        try damage(["cards","B","wave","slotOffsetBytes"],0)
        try damage(["cards","A","secondWave","slotStartBytes"],262144)
        try damage(["cards","B","secondWave","registryID"],"0x123")
        try damage(["synchronized"],true)
        try data.write(to:manifest)
        let other=directory.appendingPathComponent("v\(version)-B-wave2.raw")
        var bytes=try Data(contentsOf:other)
        bytes[3]^=1
        try bytes.write(to:other)
        reject {try DMAWindow.open(manifest,selection:"A1")}
        bytes[3]^=1
        try bytes.write(to:other)
        _=try DMAWindow.open(manifest,selection:"B2")
        print("Shared pair: four ordered windows, all 32768 ADC words and 11 damaged archives checked")
    }
}


extension DirectTests {
    private static func orderedDepth() throws {
        let labels=DepthSource.labels
        let ids=["A":"0x123","B":"0xabc"]
        func planned(_ n:Int) -> DepthRequest {
            let label=labels[n]
            return DepthRequest(role:n<2 ? .a:.b,label:label,ids:ids)
        }
        for first in labels.indices {
            for limit in first...labels.count {
                let start=planned(first),stop=StreamStop()
                var i=first
                if limit==first {stop.request()}
                let completed=try start.remaining(stop:stop,select:{planned(i)}) { item in
                    precondition(item.label==labels[i])
                    i+=1
                    if i==limit {stop.request()}
                    return item.label
                }
                precondition(i==limit && completed==Array(labels[first..<limit]))
            }
        }
        for point in labels.indices {
            for change in 0..<6 {
                var i=0
                let stop=StreamStop()
                do {
                    let finished=try planned(0).remaining(stop:stop,select:{
                        let current=planned(i)
                        if i != point {return current}
                        switch change {
                        case 0: throw ScopeError("Scan failed")
                        case 1: return planned((i+1)%4)
                        case 2: return DepthRequest(role:current.role,label:current.label,ids:["A":"0x123","B":"0xddd"])
                        case 3: return DepthRequest(role:current.role == .a ? .b:.a,label:current.label,ids:ids)
                        case 4: stop.request()
                        default: break
                        }
                        return current
                    }) { item in
                        if i==point && change==5 {throw ScopeError("File save failed")}
                        i+=1
                        return item.label
                    }
                    precondition(change==4 && finished==Array(labels.prefix(point)))
                } catch {
                    precondition(change != 4 && error is ScopeError)
                }
                precondition(i==point)
            }
        }
        print("Long records: 14 ordered stops and 24 state changes, failures and stop boundaries checked")
    }

    private static func depthSchedule() {
        func board(_ tx:Int) -> [String:Int] {
            var p=["ProbeVersion":87,"PCICommand":0,"Recheck":2,"CrossReady":1,"CrossFailure":0,"CrossArmed":0,
                   "CrossStage":9,"CrossFlags":32767,"CrossSource":tx,"CrossEntered":2,"CrossPassed":2,
                   "CrossPulses":2*tx,"CrossReleased":tx,"CrossIdle":1,"CrossStopped":65535,"CrossRestored":1,
                   "CrossEventsReady":1,"CrossEventsFailure":0,"CrossEventsFlags":13959,"CrossEventsDMA":0xeff,
                   "CrossEventsPrepared":3,"CrossEventsCompleted":3,"CrossEventsStopped":65535,
                   "CrossEventsTags":0x9c,"CrossEventsChanged":8,"CrossEventsBytes":64,
                   "CrossEventsZero":4,"CrossEventsStatus":0xc03,"CrossEventsRetained":0,
                   "CrossEventsEvidence":562,"CrossEventsReads":258,"CrossEventsWrites":75]
            if tx==0 {p["CrossWaitUS"]=123}
            let wave=["Ready":1,"Failure":0,"Restored":1,"Prepared":3,"Completed":3,"DMA":0xeff,
                      "Stopped":65535,"Flags":4095,"Route":1,"Changed":2080,"Bytes":16640,
                      "Reads":215,"Writes":81,"Evidence":48]
            for prefix in ["CrossWave","CrossSecondWave"] {
                for (k,v) in wave {p[prefix+k]=v}
            }
            return p
        }
        let a=board(1),b=board(0)
        var pair=[a,b]
        for (i,label) in ["A1","A2","B1","B2"].enumerated() {
            precondition(DepthRequest.next(pair)==label && !RingReport.canStart(pair,card:"A"))
            let current=i/2,slot=i%2
            for j in 0...1 {
                for key in ["Recheck","CrossEventsStatus","CrossSecondWaveReady","PCICommand","CrossWaveEvidence"] {
                    var bad=pair
                    bad[j].removeValue(forKey:key)
                    precondition(DepthRequest.next(bad)==nil && !RingReport.canStart(bad,card:"A"))
                }
            }
            let pending=["DepthAnchor":1,"DepthClosed":slot,"DepthCompleted":688,"DepthFailure":0,
                         "DepthFirst":100008,"DepthMatches":687,"DepthMaxUS":520,"DepthReady":1,
                         "DepthRestored":1,"DepthSlot":slot,"DepthStop":22000000,"DepthTotalUS":311022]
            for (k,v) in pending {pair[current][k]=v}
            precondition(DepthRequest.next(pair)==nil && !RingReport.canStart(pair,card:"A"))
            pair[current]["DepthClosed"]=slot+1
            for key in pending.keys {
                var bad=pair
                bad[current].removeValue(forKey:key)
                precondition(DepthRequest.next(bad)==nil && !RingReport.canStart(bad,card:"A"))
            }
            for (k,v) in ["DepthFailure":1,"DepthRestored":0,"DepthMatches":686,"DepthTotalUS":Int.max,
                          "DepthFirst":Int.max,"DepthStop":21120000,"DepthAnchor":2] {
                var bad=pair
                bad[current][k]=v
                precondition(DepthRequest.next(bad)==nil && !RingReport.canStart(bad,card:"A"))
            }
        }
        precondition(DepthRequest.next(pair)==nil && DepthRequest.next([a,pair[1]])==nil)
        precondition(RingReport.predecessor(pair)==3 && RingReport.nextRound(pair,card:"A")==1)
        precondition(!RingReport.canStart(pair,card:"B"))
        let stream=["RingSource":3,"RingLimit":1042,"RingEarly":1,"RingRound":1,"RingClosed":1,
                    "RingPrevious":0,"RingHighWater":1,"RingAck":70,"StreamPrior":1,"StreamReady":1,
                    "StreamFailure":0,"StreamFlags":0x7c7f,"StreamEntered":71,"StreamCompleted":71,
                    "StreamMatches":70,"StreamDivisor":1250,"StreamIdle":1,"StreamStopped":65535,
                    "StreamRetained":0,"StreamRestored":1,"StreamStable":3000000,"StreamBias":0]
        for k in ["DepthClosed","CrossSecondWaveReady","CrossEventsStatus","PCICommand","ProbeVersion"] {
            var bad=pair
            bad[1].removeValue(forKey:k)
            precondition(!RingReport.canStart(bad,card:"A"))
        }
        pair[0].merge(stream) {_,v in v}
        precondition(RingReport.nextRound(pair,card:"B")==1 && !RingReport.canStart(pair,card:"A"))
        for (k,v) in ["RingSource":2,"StreamPrior":0,"RingClosed":0,"RingRound":2,"DepthFailure":1] {
            var bad=pair
            bad[0][k]=v
            precondition(!RingReport.canStart(bad,card:"B"))
        }
        pair[1].merge(stream) {_,v in v}
        precondition(RingReport.nextRound(pair,card:"A")==2 && !RingReport.canStart(pair,card:"B"))
        // Independent finite records must also be complete on both cards.
        var independent=["PCICommand":0,"ProbeVersion":87,"Recheck":2]
        let record=["Polls":2,"Sources":4,"Pulses":0,"ProgressCount":0,"IdlePolls":4,"Bytes":0,
                    "AfterBytes":0,"Status":0xc03,"State":10,"Ready":1,"Failure":0,"Flags":32767,
                    "Restored":1,"Idle":1,"Reads":195,"Writes":55,"Stopped":65535,"InitialBytes":0,
                    "InitialCount":0,"Count":2,"AfterCount":2]
        let events=["Bytes":80,"Tags":188,"ZeroCreditChecks":4,"Baseline":2,"Writes":75,
                    "Flags":13959,"CompletionStatus":0xc03,"DMA":3839,"Failure":0,"Evidence":562,
                    "Ready":1,"Deferred":1,"Route":1,"Completed":3,"Changed":10,"Restored":1,
                    "Prepared":3,"Stopped":65535,"Reads":258]
        for (i,prefix) in ["","Again"].enumerated() {
            let previous=independent
            for (key,value) in record {independent[prefix+"Record"+key]=value}
            for (key,value) in events {independent[prefix+"Events"+key]=value}
            for (key,value) in SharedCapture.waveFields(a) {independent[prefix+key]=value}
            if i>0 {independent["AgainRecordInitialCount"]=2}
            let ready=[independent,independent]
            precondition(RingReport.predecessor(ready)==i+1 && RingReport.nextRound(ready,card:"A")==1)
            precondition(!RingReport.canStart([previous,independent],card:"A"))
            precondition(!RingReport.canStart([independent,pair[1]],card:"A"))
            for key in ["RecordAfterBytes","EventsEvidence","WaveBytes","SecondWaveReady"] {
                var altered=independent
                altered.removeValue(forKey:prefix+key)
                precondition(!RingReport.canStart([altered,independent],card:"A"))
            }
            var prior=independent.merging(stream) {_,v in v}
            prior["RingSource"]=i+1
            prior["StreamPrior"]=i+1
            precondition(RingReport.nextRound([prior,independent],card:"B")==1)
        }
        print("Depth schedule: A1, A2, B1, B2, prior receipts, incomplete slots and malformed counts checked")
    }
}
