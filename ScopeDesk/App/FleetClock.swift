import Foundation

/// Evidence from a single sealed acquisition. Startup receipts provide the
/// reference source. Host pulse writes and hardware event counters have
/// different units and neither measures the phase of an ADC aperture.
struct FleetClock:Encodable,Equatable,Sendable {
    struct Member:Encodable,Equatable,Sendable {
        let port:Int
        let armedBeforePulseUS:Int?
        let elapsedTicks:[UInt64]?
        let elapsedMinusSourceTicks:[Int64]?
    }
    let reference="PXI_Clk10"
    let route="PXI_Trig0"
    let sourcePort:Int
    let samplePhaseVerified=false
    let members:[Member]
    let pulseWritesUS:Int?
    let nominalTickPS:Int?
    let intervalCount:Int
    let maxIntervalSpreadTicks:UInt64?

    init(ports:[Int],pulses:[DuoStart]) throws {
        guard let pulse=pulses.first,ports.count==pulses.count+1,
              Self.distinct(ports),pulses.allSatisfy({
                  $0.route=="PXI_Trig0" && $0.source=="A" && $0.pulses==1 &&
                  $0.pulseWritesUS==pulse.pulseWritesUS && $0.comparatorKey==nil && $0.waitAfterBArmUS>=0
              }) else {throw StartProof.invalid}
        sourcePort=ports[0]
        pulseWritesUS=pulse.pulseWritesUS
        nominalTickPS=nil
        intervalCount=0
        maxIntervalSpreadTicks=nil
        members=ports.enumerated().map {i,port in
            Member(port:port,armedBeforePulseUS:i>0 ? pulses[i-1].waitAfterBArmUS:nil,
                   elapsedTicks:nil,elapsedMinusSourceTicks:nil)
        }
    }

    private static var invalid:ScopeError {
        ScopeError(L("The event counters disagree across the group."))
    }

    /// Compare every segment interval across *all* modules. Checking each
    /// listener against the source alone can hide a two-tick discrepancy
    /// between two listeners on opposite sides of the common count.
    init(ports:[Int],events:[[UInt64]]) throws {
        guard Self.distinct(ports),events.count==ports.count,let a=events.first,
              [2,4,8,16].contains(a.count),events.allSatisfy({ row in
                  row.count==a.count && row[0]>0 && row[a.count-1]<(UInt64(1)<<61) &&
                  zip(row,row.dropFirst()).allSatisfy({$0<$1})
              }) else {throw Self.invalid}
        var spread:UInt64=0
        for i in 0..<(a.count-1) {
            for j in (i+1)..<a.count {
                var lo=UInt64.max,hi:UInt64=0
                for row in events {
                    let ticks=row[j]-row[i]
                    lo=min(lo,ticks)
                    hi=max(hi,ticks)
                }
                guard hi-lo<=1 else {throw Self.invalid}
                spread=max(spread,hi-lo)
            }
        }
        sourcePort=ports[0]
        pulseWritesUS=nil
        nominalTickPS=6400
        intervalCount=a.count*(a.count-1)/2
        maxIntervalSpreadTicks=spread
        let elapsed=a.map {$0-a[0]}
        members=events.enumerated().map {i,row in
            let ticks=row.map {$0-row[0]}
            let errors=zip(ticks,elapsed).map {Int64($0)-Int64($1)}
            return Member(port:ports[i],armedBeforePulseUS:nil,elapsedTicks:ticks,elapsedMinusSourceTicks:errors)
        }
    }

    private static func distinct(_ ports:[Int]) -> Bool {
        (2...255).contains(ports.count) && Set(ports).count==ports.count &&
            ports.allSatisfy({(0...255).contains($0) && $0 != 4})
    }
}
