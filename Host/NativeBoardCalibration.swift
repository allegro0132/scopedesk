#if PXIE_NATIVE_DESK && os(macOS)
import Foundation

/// A complete, volatile correction for one exact binding and one live
/// front preset. Never modifies the module's calibration tables. The
/// measurements are small aggregates, never the acquired waveform.
final class NativeBoardCalibration {
    static let sources=[LiveRefComparator(input:0,rising:true),.init(input:0,rising:false),
                        .init(input:1,rising:true),.ch1Falling]
    static var count:Int {count(nil)}
    static func count(_ bandMHz:UInt32?)->Int {
        sources.reduce(LiveRefDC.count) {$0+LiveRefAlignment.count($1,bandMHz)}
    }

    struct Entry:Codable,Equatable {
        let adc:LiveRefDC
        let edges:[LiveRefAlignment]
        let temperature:BoardTemperature.Window?

        func verify(_ id:FleetBinding,hash:String?=nil,full:Bool,bandMHz:UInt32?=nil)throws->Report {
            let boot=LiveRefAlignmentCache.boot
            let h=hash ?? adc.tableSHA256
            let fit=try adc.checked(for:id,boot:boot,hash:h,bandMHz:bandMHz)
            guard edges.count==(full ? sources.count:0),bandMHz==nil || temperature==nil else {throw LiveRefAlignment.invalid}
            var ordinal=fit.lastOrdinal,ref=adc.readings.last!.reference
            var results=[LiveRefCorrection]()
            for (i,edge) in edges.enumerated() {
                let c=try edge.checked(for:id,boot:boot,hash:h,bandMHz:bandMHz)
                guard c.exactStep==nil,c.source==sources[i],let first=edge.firstPoint,first.ordinal==ordinal+1,
                      first.reference>ref else {throw LiveRefAlignment.invalid}
                results.append(c)
                ordinal=edge.points.last!.ordinal
                ref=edge.points.last!.reference
            }
            let thermal=try temperature?.verify(id,first:fit.firstOrdinal,through:ordinal)
            return Report(adc:fit,comparators:results,through:ordinal,temperature:thermal,bandwidthMHz:fit.bandwidthMHz)
        }
    }
    struct Report:Sendable,Equatable,Encodable {
        let adc:LiveRefDC.Checked
        let comparators:[LiveRefCorrection]
        let through:Int
        let temperature:BoardTemperature.RangeReport?
        let frontMVpp=1000,bandwidthMHz:Int,inputOhms=1_000_000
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
    private var temperature:BoardTemperature.Window?
    private(set) var report:Report?
    let bandMHz:UInt32?
    init(_ id:FleetBinding,full:Bool,bandMHz:UInt32?=nil) {self.id=id;self.full=full;self.bandMHz=bandMHz}
    var first:LiveRefSettings {LiveRefDC.request(id,0,bandMHz:bandMHz)!}

    func append(_ frame:LiveRefFrame)throws {
        let n=points.count
        guard let h=frame.tableSHA256,h.utf8.count==64,hash==nil || h==hash,
              frame.settings==LiveRefDC.request(id,n,bandMHz:bandMHz),let v=frame.dcModelMV else {throw SD200Plan.changed}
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
        _=try adc.checked(for:id,boot:LiveRefAlignmentCache.boot,hash:hash ?? "",bandMHz:bandMHz)
    }
    func append(_ alignment:LiveRefAlignment)throws {
        guard full,edges.count<Self.sources.count,alignment.exactStep==nil,alignment.source==Self.sources[edges.count],
              let h=hash else {throw LiveRefAlignment.invalid}
        _=try alignment.checked(for:id,boot:LiveRefAlignmentCache.boot,hash:h,bandMHz:bandMHz)
        edges.append(alignment)
    }
    func bracket(_ before:BoardTemperature,_ after:BoardTemperature)throws {
        guard bandMHz==nil,temperature==nil,before.id==id,after.id==id,let first=points.first,
              let last=edges.last?.points.last?.ordinal ?? points.last?.ordinal else {throw BoardTemperature.invalid}
        let window=BoardTemperature.Window(start:before.words,end:after.words)
        let verified=try window.verify(id,first:first.ordinal,through:last)
        guard verified.start==before,verified.end==after else {throw BoardTemperature.invalid}
        temperature=window
    }
    static func key(_ id:FleetBinding,_ full:Bool,_ band:UInt32?)->String {
        "ScopeDesk.SelfCal.v1.\(id.port).\(full ? "full":"dc")"+(band.map{".MHz\($0)"} ?? "")
    }
    static func load(_ id:FleetBinding,hash:String?=nil,full:Bool,bandMHz:UInt32?=nil)->Report? {
        guard let data=UserDefaults.standard.data(forKey:key(id,full,bandMHz)),data.count<=131072,
              let e=try? JSONDecoder().decode(Entry.self,from:data) else {return nil}
        return try? e.verify(id,hash:hash,full:full,bandMHz:bandMHz)
    }
    static func latest(_ id:FleetBinding,bandMHz:UInt32?=nil)->Report? {
        [false,true].compactMap {load(id,full:$0,bandMHz:bandMHz)}.max {$0.adc.lastOrdinal<$1.adc.lastOrdinal}
    }
    func commit()throws {
        let evidence=Entry(adc:adc,edges:edges,temperature:temperature)
        let verified=try evidence.verify(id,full:full,bandMHz:bandMHz)
        let data=try JSONEncoder().encode(evidence)
        let p=try Chassis.scan().fleetEndpoint(id).probe
        guard data.count<=131072,try JSONDecoder().decode(Entry.self,from:data)==evidence,
              TomicFrontPreset(snapshot:p)==LiveRefIO(bandMHz:bandMHz).frontPreset,
              bandMHz==nil || (p["LiveBandProtocol"]==1 && p["VolatileBandCalProtocol"]==1 &&
                                p["LiveRefBand"]==verified.bandwidthMHz),
              (bandMHz==nil && p["TemperatureProtocol"]==1 ?
                verified.temperature?.end.matches(p)==true:verified.temperature==nil),
              p["VolatileCalProtocol"]==1,p["LiveRefReady"]==1,p["LiveRefRestored"]==1,
              p["LiveRefRetained"]==0,p["LiveRefInFlight"]==0,p["LiveRefOrdinal"]==verified.through
        else {throw SD200Plan.changed}
        let key=Self.key(id,full,bandMHz)
        let old=UserDefaults.standard.data(forKey:key)
        UserDefaults.standard.set(data,forKey:key)
        guard Self.load(id,hash:hash,full:full,bandMHz:bandMHz)==verified else {
            if let old {UserDefaults.standard.set(old,forKey:key)}
            else {UserDefaults.standard.removeObject(forKey:key)}
            throw LiveRefAlignment.invalid
        }
        report=verified
    }
}
#endif
