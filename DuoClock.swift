import Foundation

/// Compare two monotone hardware write cursors on the part of the Mac
/// timeline bracketed by observations from both devices. A cursor is a
/// byte count, never a trigger epoch or the time of an individual sample.
struct DuoClock:Encodable,Equatable {
    struct Fit:Encodable,Equatable {
        let observations,maxReadUS:Int
        let groupsPerSecond,endpointGroupsPerSecond,maxResidualGroups:Double
        let lowerAdvanceGroups,upperAdvanceGroups:Double
    }
    struct Comparison:Encodable,Equatable {
        let commonBeginUS,commonEndUS:Int
        let a,b:Fit
        let bOverAPPM,endpointBOverAPPM:Double
        let fittedDifferenceGroups,lowerDifferenceGroups,upperDifferenceGroups:Double
    }

    let probeVersion,divisor,windowsPerCard:Int
    let origin,manifestSHA256:String
    let frameSHA256:[String]
    let comparison:Comparison?
    let triggerShared:Bool,phaseVerified=false,timebaseVerified=false,synchronized=false

    /// Work in small integer microseconds relative to the earlier arm.
    /// Some valid absolute host counters cannot be represented by Double.
    struct Read {
        let before,after,bytes:Int
        var time:Double {Double(before+after)/2}
        var groups:Double {Double(bytes)/8}
    }

    static func compare(_ a:[Read],_ b:[Read])->Comparison? {
        guard a.count==b.count,a.count>=8,
              let a0=a.first,let b0=b.first,let a1=a.last,let b1=b.last else {return nil}
        let start=max(a0.after,b0.after),end=min(a1.before,b1.before)
        guard start>=0,end>start,end<=Int(UInt32.max) else {return nil}
        func fit(_ all:[Read])->Fit? {
            var lastTime = -1,lastBytes=0
            for p in all {
                guard p.before>lastTime,p.after>=p.before,p.after<=Int(UInt32.max),
                      p.bytes>lastBytes,p.bytes<=Int(UInt32.max) else {return nil}
                lastTime=p.after
                lastBytes=p.bytes
            }
            // For each boundary retain the last cursor wholly before it
            // and the first wholly after it. No statistical noise model.
            guard let lo0=all.last(where:{$0.after<=start}),let hi0=all.first(where:{$0.before>=start}),
                  let lo1=all.last(where:{$0.after<=end}),let hi1=all.first(where:{$0.before>=end})
            else {return nil}
            let rows=all.filter {$0.before>=start && $0.after<=end}
            guard rows.count>=8,let first=rows.first,let last=rows.last,first.time<last.time else {return nil}
            let n=Double(rows.count)
            let center=rows.reduce(0.0){$0+$1.time}/n
            let mean=rows.reduce(0.0){$0+$1.groups}/n
            var xx=0.0,xy=0.0,width=0
            for p in rows {
                let x=p.time-center
                xx+=x*x
                xy+=x*(p.groups-mean)
                width=max(width,p.after-p.before)
            }
            guard xx>0,xy>0 else {return nil}
            let slope=xy/xx
            var residual=0.0
            for p in rows {residual=max(residual,abs((p.groups-mean)-slope*(p.time-center)))}
            let endpoint=(last.groups-first.groups)/(last.time-first.time)
            return Fit(observations:rows.count,maxReadUS:width,groupsPerSecond:1e6*slope,
                       endpointGroupsPerSecond:1e6*endpoint,maxResidualGroups:residual,
                       lowerAdvanceGroups:lo1.groups-hi0.groups,upperAdvanceGroups:hi1.groups-lo0.groups)
        }
        guard let x=fit(a),let y=fit(b) else {return nil}
        return Comparison(commonBeginUS:start,commonEndUS:end,a:x,b:y,
            bOverAPPM:(y.groupsPerSecond/x.groupsPerSecond-1)*1e6,
            endpointBOverAPPM:(y.endpointGroupsPerSecond/x.endpointGroupsPerSecond-1)*1e6,
            fittedDifferenceGroups:(y.groupsPerSecond-x.groupsPerSecond)*Double(end-start)/1e6,
            lowerDifferenceGroups:y.lowerAdvanceGroups-x.upperAdvanceGroups,
            upperDifferenceGroups:y.upperAdvanceGroups-x.lowerAdvanceGroups)
    }

    init(_ pair:DuoRecording) throws {
        let index=pair.index
        guard try DuoRecording.build(pair.a,pair.b)==index else {throw DuoRecording.invalid}
        let arms=index.timing.arms
        let epoch=min(arms[0].beginUS,arms[1].beginUS)
        func timeline(_ file:RingFile,_ j:Int) throws -> [Read] {
            let delay=Int(arms[j].beginUS-epoch)
            guard file.pairedLatches.count==file.report.frames else {throw DuoRecording.invalid}
            return file.pairedLatches.map { Read(before:delay+$0.beforeUS,after:delay+$0.afterUS,bytes:$0.rawBytes) }
        }
        triggerShared=index.timing.triggerShared
        probeVersion=index.probeVersion
        origin=index.origin
        divisor=index.divisor
        frameSHA256=index.frameSHA256
        manifestSHA256=try pair.codeReport().manifestSHA256
        windowsPerCard=index.timing.windowsPerCard
        comparison=try Self.compare(timeline(pair.a,0),timeline(pair.b,1))
    }
}
