import Foundation

/// Location relative to slot zero within one record. No counter epoch
/// is shared across cards. All positions use the routed, coarse reference.
struct CrossWindow: Codable, Equatable {
    let record, firstGroup, seekBytes, discardBefore, discardAfter: Int
    let referenceGroup,groups:Int
    var referenceIndex: Int { firstGroup+referenceGroup }

    init(_ segment:TimedSegment, prior:UInt64, observedBytes:UInt64, layout:ReferenceLayout = .divided) throws {
        let error=ScopeError("Shared-reference record count, timestamp or readout range mismatch")
        guard segment.tdc==nil, let start=UInt64(segment.start),
              let reference=UInt64(segment.reference),let stop=UInt64(segment.stopCount),
              (1...2).contains(segment.record), (segment.record==1)==(prior==0),
              start>prior,reference>start,reference<1<<61,segment.reference==segment.sync,
              String(reference-start)==segment.referenceMinusStart,
              segment.referenceSpacing==(prior==0 ? nil : String(reference-prior)),
              (1...UInt64(layout.stride/64)).contains(stop),
              (64..<stop*64).contains(observedBytes) else { throw error }
        let ticks=reference-start
        let divisor=UInt64(layout.divisor)
        guard ticks>=128*divisor,(layout == .divided || ticks>=UInt64(PXIeCrossPreTicks)),
              ticks<=UInt64(layout.stride/64)*divisor else { throw error }
        let referenceIndex=ticks*8/divisor
        guard observedBytes-64<=referenceIndex*8 else { throw error }
        groups=2048;referenceGroup=1024
        firstGroup=Int(referenceIndex)-1024
        seekBytes=firstGroup/16*128
        discardBefore=firstGroup-seekBytes/8
        discardAfter=PXIeWaveBytes/8-groups-discardBefore
        record=segment.record
        guard (layout == .fullRate || seekBytes/128<=Int(UInt16.max)),
              UInt64(seekBytes+PXIeWaveBytes)<=stop*64,
              discardBefore>=0,discardBefore<16,discardAfter>=0 else { throw error }
    }
}

struct CrossTiming: Encodable {
    let windowsA,windowsB:[CrossWindow]
    let intervalTicksA,intervalTicksB:UInt64
    let intervalDifferenceBMinusA:Int64
    let withinOneGroup:Bool
    let fitsHostObservations:Bool
    let sampleSkewCalibrated=false
    let absoluteEpochShared=false
    let timebaseVerified=false
    let verified:Bool

    static func positions(_ card:ReferenceBurst,_ events:[TimedSegment]) throws -> [CrossWindow] {
        let error=ScopeError("Missing two independent reference timestamps")
        guard card.verified,events.count==2 else { throw error }
        var prior:UInt64=0
        var windows=[CrossWindow]()
        for (i,segment) in events.enumerated() {
            guard segment.record==i+1,let ref=UInt64(segment.reference) else { throw error }
            let raw=card.path[i+14]&0xffffffff
            windows.append(try CrossWindow(segment,prior:prior,observedBytes:raw,layout:card.layout))
            prior=ref
        }
        return windows
    }

    /// A bounds the first write with the following controller observation.
    /// B brackets the edge by its last wait and first non-wait observations.
    /// Each host timestamp is truncated to integer microseconds. Compare
    /// interval bounds with nominal 625/4 counter ticks per microsecond.
    static func fits(_ card:ReferenceBurst,_ interval:UInt64) -> Bool {
        guard card.verified else { return false }
        let t=card.times, i=card.source ? 3 : 1
        guard t[i+5]>=t[2],t[7]>=t[i],t[7]-t[i]<350000 else { return false }
        let a=t[i+5]-t[2], b=t[7]-t[i]
        let low=(a>0 ? a-1 : 0)*625/4
        let high=((b+1)*625+3)/4
        return interval>=low && interval<=high
    }

    init(_ pair:ReferencePair, a:[TimedSegment], b:[TimedSegment]) throws {
        guard pair.verified else { throw ScopeError("Shared reference trigger failed verification") }
        windowsA=try Self.positions(pair.a,a)
        windowsB=try Self.positions(pair.b,b)
        guard let ia=a[1].referenceSpacing.flatMap(UInt64.init),
              let ib=b[1].referenceSpacing.flatMap(UInt64.init) else {
            throw ScopeError("Missing inter-segment reference interval")
        }
        intervalTicksA=ia
        intervalTicksB=ib
        intervalDifferenceBMinusA=Int64(ib)-Int64(ia)
        withinOneGroup=intervalDifferenceBMinusA.magnitude*8<UInt64(pair.a.layout.divisor)
        fitsHostObservations=Self.fits(pair.a,ia) && Self.fits(pair.b,ib)
        verified=withinOneGroup && fitsHostObservations
    }
}

/// One blocking DriverKit call per card. The wait flag is an announcement,
/// never a queue for commands. No callback is needed for either card to stop.
struct ReferenceTrial: Encodable {
    let verified:Bool
    let pair:ReferencePair?
    let sourceOnly,receiverOnly:ReferenceBurst?
    let errors:[String]
    let announcedUS:UInt64?
    let receiverEvents,sourceEvents:DMAEvents?
    let receiverWindows,sourceWindows:[CrossWindow]?
    let timing:CrossTiming?

    static func locations(_ card:ReferenceBurst?,_ events:DMAEvents?) -> [CrossWindow]? {
        guard let c=card,let e=events,c.busMasterRequested,c.verified,e.card==c.card,e.registryID==c.registryID,
              e.verified,e.zeroCreditChecks==4,e.statusAtCompletion==0xc03,
              e.hostWindowUS[0]>=c.path[8],e.hostWindowUS[0]<=c.path[9],
              e.hostWindowUS[1]>=c.times[11],e.hostWindowUS[1]<=c.times[12],
              c.times[12]-c.times[11]>=UInt64(e.dma.busMasterWindowUS),
              let gap=e.segments.last?.referenceSpacing.flatMap(UInt64.init),
              CrossTiming.fits(c,gap) else {return nil}
        return try? CrossTiming.positions(c,e.segments)
    }

    init(_ a:ReferenceBurst?,_ b:ReferenceBurst?,_ stamp:UInt64?,_ notes:[String],
         _ receive:DMAEvents?=nil,_ send:DMAEvents?=nil,joint:Bool=false) {
        receiverEvents=receive; sourceEvents=send
        receiverWindows=Self.locations(b,receive)
        sourceWindows=Self.locations(a,send)
        if let a, let b {
            let p=ReferencePair(a:a,b:b)
            pair=p
            sourceOnly=nil;receiverOnly=nil
            let common=p.verified && notes.isEmpty && stamp==b.times[0]
            let received=b.busMasterRequested ? receiverWindows?.count==2 : receive==nil
            if joint,let receive,let send {
                timing=try? CrossTiming(p,a:send.segments,b:receive.segments)
                verified=common && received && sourceWindows?.count==2 && timing?.verified==true &&
                    b.times[13]>=b.times[7] && b.times[14]>=a.path[12] &&
                    b.times[11]>=b.times[14] && b.times[11]>a.times[12] && b.times[15]>0
            } else {
                timing=nil
                verified=common && received && !joint && !a.busMasterRequested &&
                    b.times[13...].allSatisfy({$0==0}) && send==nil
            }
        } else {
            verified=false; pair=nil; sourceOnly=a; receiverOnly=b; timing=nil
        }
        announcedUS=stamp;errors=notes
    }
}

enum SharedCapture {
    static func waveFields(_ p:[String:Int])->[String:Int] {
        var fields=[String:Int]()
        for (key,v) in p where key.hasPrefix("CrossWave") || key.hasPrefix("CrossSecondWave") {
            fields[String(key.dropFirst(5))]=v
        }
        return fields
    }

    static func completed(_ boards:[[String:Int]]) -> Bool {
        guard boards.count==2,(boards[1]["CrossWaitUS"] ?? 0)>0 else {return false}
        for (i,p) in boards.enumerated() {
            let source=i==0 ? 1 : 0
            let expected=["PCICommand":0,"CrossReady":1,"CrossFailure":0,"CrossArmed":0,
                "CrossStage":9,"CrossFlags":32767,"CrossSource":source,"CrossEntered":2,"CrossPassed":2,
                "CrossPulses":2*source,"CrossReleased":source,"CrossIdle":1,"CrossStopped":65535,"CrossRestored":1,
                "CrossEventsReady":1,"CrossEventsFailure":0,"CrossEventsFlags":13959,"CrossEventsDMA":0xeff,
                "CrossEventsPrepared":3,"CrossEventsCompleted":3,"CrossEventsStopped":65535,
                "CrossEventsTags":0x9c,"CrossEventsChanged":8,"CrossEventsBytes":64,
                "CrossEventsZero":4,"CrossEventsStatus":0xc03,"CrossEventsRetained":0]
            guard expected.allSatisfy({p[$0.key]==$0.value}),
                  DMALink.proof(p["CrossEventsEvidence"] ?? 0,wide:true),
                  [73,75].contains(p["CrossEventsWrites"] ?? 0),
                  (p["CrossEventsReads"] ?? 0)>=222,
                  !p.contains(where:{ (($0.key.hasSuffix("Failure") || $0.key.hasSuffix("Retained")) && $0.value != 0)
                    || $0.key.hasPrefix("Record") || $0.key.hasPrefix("Wave") || $0.key.hasPrefix("Stream") ||
                       p.hasLiveActivity($0.key) || $0.key.hasPrefix("Listen") }) else {return false}
        }
        return true
    }
}


/// Playback decodes the two packets independently from their event words.
/// A saved "verified" flag alone cannot enable the large-slot geometry.
struct SharedPlayback:Decodable {
    struct Bursts:Decodable {
        let a,b:ReferenceBurst
        let verified,sampleSkewCalibrated,waveformsTransferred:Bool
        let referenceSource,triggerSource:String
        let observationWindowsUS:[UInt64]
        func checked() throws -> ReferencePair {
            let error=ScopeError("Shared-trigger state or bus master handoff mismatch")
            for (role,c) in [("A",a),("B",b)] {
                let raw=try ReferenceBurst(card:role,id:c.registryID,path:c.path,control:c.control,
                                           trace:c.trace,times:c.times,eventDMA:true)
                guard raw.verified,raw==c else {throw error}
            }
            let p=ReferencePair(a:a,b:b)
            guard p.verified,verified,p.observationWindowsUS==observationWindowsUS,
                  p.referenceSource==referenceSource,p.triggerSource==triggerSource,
                  !sampleSkewCalibrated,!waveformsTransferred,b.times[13]>=b.times[7],
                  b.times[14]>=a.path[12],b.times[11]>a.times[12],b.times[15]>0 else {throw error}
            return p
        }
    }

    struct Packet:Decodable {
        struct DMA:Decodable {
            let card,registryID:String
            let engine,prepared,completed,afterStopMask,transferredBytes:Int
            let busMasterWindowUS:UInt64
            let verified,engineStopped,linkCleared,busMasterDisabled,pciRestored,buffersRetained:Bool
        }
        let card,registryID:String
        let verified,transferVerified,deferred,timebaseVerified,synchronizationVerified:Bool
        let observedBytes,changedWords,tagMask,zeroCreditChecks,statusAtCompletion:Int
        let events:[TopazEvent]
        let hostWindowUS:[UInt64]
        let segments:[TimedSegment]
        let dma:DMA

        func checked(_ burst:ReferenceBurst) throws -> [TimedSegment] {
            let invalid=ScopeError("Raw shared-trigger events do not match the segment or device")
            guard burst.card==card,burst.registryID==registryID,dma.registryID==registryID,dma.card==card,
                  verified,transferVerified,deferred,!timebaseVerified,!synchronizationVerified,
                  observedBytes==64,changedWords==8,tagMask==156,zeroCreditChecks==4,statusAtCompletion==0xc03,
                  dma.verified,dma.engine==2,dma.engineStopped,dma.linkCleared,dma.busMasterDisabled,
                  dma.pciRestored,!dma.buffersRetained,dma.prepared==3,dma.completed==3,
                  dma.afterStopMask==65535,dma.transferredBytes==64,events.count==8,hostWindowUS.count==2,
                  burst.path[8]<=hostWindowUS[0],hostWindowUS[0]<=burst.path[9],
                  burst.times[11]<=hostWindowUS[1],hostWindowUS[1]<=burst.times[12],
                  dma.busMasterWindowUS<=burst.times[12]-burst.times[11] else {throw invalid}
            let words=try events.map { e -> UInt64 in
                guard e.raw.hasPrefix("0x"),let word=UInt64(e.raw.dropFirst(2),radix:16),
                      e==TopazEvent(word) else {throw invalid}
                return word
            }
            guard let decoded=TimedSegment.decode(words,routed:true),decoded==segments else {throw invalid}
            return decoded
        }
    }
    struct Timing:Decodable {
        let intervalTicksA,intervalTicksB:UInt64
        let intervalDifferenceBMinusA:Int64
        let verified,sampleSkewCalibrated,absoluteEpochShared,timebaseVerified,withinOneGroup,fitsHostObservations:Bool
        let windowsA,windowsB:[CrossWindow]
    }
    let announcedUS:UInt64
    let verified:Bool
    let errors:[String]
    let pair:Bursts
    let sourceEvents,receiverEvents:Packet
    let sourceWindows,receiverWindows:[CrossWindow]
    let timing:Timing

    func checked() throws -> CrossTiming {
        let p=try pair.checked()
        let t=try CrossTiming(p,a:sourceEvents.checked(p.a),b:receiverEvents.checked(p.b))
        guard t.verified,verified,errors.isEmpty,announcedUS==p.b.times[0],
              sourceWindows==t.windowsA,receiverWindows==t.windowsB,
              sourceWindows==timing.windowsA,receiverWindows==timing.windowsB,
              t.intervalTicksA==timing.intervalTicksA,t.intervalTicksB==timing.intervalTicksB,
              t.intervalDifferenceBMinusA==timing.intervalDifferenceBMinusA,
              timing.verified,timing.withinOneGroup,timing.fitsHostObservations,
              !timing.sampleSkewCalibrated,!timing.absoluteEpochShared,!timing.timebaseVerified else {
            throw ScopeError("Dual-board shared-trigger positions or reference intervals do not match")
        }
        return t
    }
}

