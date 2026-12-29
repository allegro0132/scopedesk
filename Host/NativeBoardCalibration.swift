#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// A complete, volatile correction for one exact binding and one live
/// front preset. Never modifies the module's calibration tables. The
/// measurements are small aggregates, never the acquired waveform.
final class NativeBoardCalibration {
    static let sources=[LiveRefComparator(input:0,rising:true),.init(input:0,rising:false),
                        .init(input:1,rising:true),.ch1Falling]
    static var count:Int {LiveRefDC.count+sources.count*LiveRefAlignment.count}

    struct Entry:Codable,Equatable {
        let adc:LiveRefDC
        let edges:[LiveRefAlignment]

        func verify(_ id:FleetBinding,hash:String?=nil,full:Bool)throws->Report {
            let boot=LiveRefAlignmentCache.boot
            let h=hash ?? adc.tableSHA256
            let fit=try adc.checked(for:id,boot:boot,hash:h)
            guard edges.count==(full ? sources.count:0) else {throw LiveRefAlignment.invalid}
            var ordinal=fit.lastOrdinal,ref=adc.readings.last!.reference
            var results=[LiveRefCorrection]()
            for (i,edge) in edges.enumerated() {
                let c=try edge.checked(for:id,boot:boot,hash:h)
                guard c.source==sources[i],edge.points[0].ordinal==ordinal+1,
                      edge.points[0].reference>ref else {throw LiveRefAlignment.invalid}
                results.append(c)
                ordinal=edge.points.last!.ordinal
                ref=edge.points.last!.reference
            }
            return Report(adc:fit,comparators:results,through:ordinal)
        }
    }
    struct Report:Sendable,Equatable,Encodable {
        let adc:LiveRefDC.Checked
        let comparators:[LiveRefCorrection]
        let through:Int
        let frontMVpp=1000,bandwidthMHz=20,inputOhms=1_000_000
        let verifiedUnmap=true
        let writesToEEPROM=false
        let externalAccuracyVerified=false
        let appliedToModule=false
    }
    let full:Bool
    let id:FleetBinding
    private var points=[LiveRefDC.Reading]()
    private var edges=[LiveRefAlignment]()
    private var hash:String?
    private(set) var report:Report?
    init(_ id:FleetBinding,full:Bool) {self.id=id;self.full=full}
    var first:LiveRefSettings {LiveRefDC.request(id,0)!}

    func append(_ frame:LiveRefFrame)throws {
        let n=points.count
        guard let h=frame.tableSHA256,h.utf8.count==64,hash==nil || h==hash,
              frame.settings==LiveRefDC.request(id,n),let v=frame.dcModelMV else {throw SD200Plan.changed}
        let row=try LiveRefDC.Reading.measure(frame,n,modelMV:v)
        if let prev=points.last {
            guard row.ordinal==prev.ordinal+1,row.reference>prev.reference else {throw SD200Plan.changed}
        }
        hash=h
        points.append(row)
    }
    private var adc:LiveRefDC {
        LiveRefDC(id:id,tableSHA256:hash ?? "",boot:LiveRefAlignmentCache.boot,readings:points)
    }
    func verifyADC()throws {
        _=try adc.checked(for:id,boot:LiveRefAlignmentCache.boot,hash:hash ?? "")
    }
    func append(_ alignment:LiveRefAlignment)throws {
        guard full,edges.count<Self.sources.count,alignment.source==Self.sources[edges.count],
              let h=hash else {throw LiveRefAlignment.invalid}
        _=try alignment.checked(for:id,boot:LiveRefAlignmentCache.boot,hash:h)
        edges.append(alignment)
    }
    private static func key(_ id:FleetBinding,_ full:Bool)->String {
        "ScopeDesk.SelfCal.v1.\(id.port).\(full ? "full":"dc")"
    }
    static func load(_ id:FleetBinding,hash:String?=nil,full:Bool)->Report? {
        guard let data=UserDefaults.standard.data(forKey:key(id,full)),data.count<=131072,
              let e=try? JSONDecoder().decode(Entry.self,from:data) else {return nil}
        return try? e.verify(id,hash:hash,full:full)
    }
    static func latestADC(_ id:FleetBinding)->LiveRefDC.Checked? {
        [false,true].compactMap {load(id,full:$0)?.adc}.max {$0.lastOrdinal<$1.lastOrdinal}
    }
    func commit()throws {
        let evidence=Entry(adc:adc,edges:edges)
        let verified=try evidence.verify(id,full:full)
        let data=try JSONEncoder().encode(evidence)
        let p=try Chassis.scan().fleetEndpoint(id).probe
        guard data.count<=131072,try JSONDecoder().decode(Entry.self,from:data)==evidence,
              p["VolatileCalProtocol"]==1,p["LiveRefReady"]==1,p["LiveRefRestored"]==1,
              p["LiveRefRetained"]==0,p["LiveRefInFlight"]==0,p["LiveRefOrdinal"]==verified.through
        else {throw SD200Plan.changed}
        let key=Self.key(id,full)
        let old=UserDefaults.standard.data(forKey:key)
        UserDefaults.standard.set(data,forKey:key)
        guard Self.load(id,hash:hash,full:full)==verified else {
            if let old {UserDefaults.standard.set(old,forKey:key)}
            else {UserDefaults.standard.removeObject(forKey:key)}
            throw LiveRefAlignment.invalid
        }
        report=verified
    }
}
#endif
