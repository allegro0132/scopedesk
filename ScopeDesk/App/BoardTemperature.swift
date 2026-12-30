import Foundation

/// One pre-capture or manual, idle-only reading of the local sensor. Neither refreshing
/// inventory nor rendering a trace is allowed to initiate a measurement.
struct BoardTemperature:Sendable,Equatable,Encodable {
    enum Result:String,Sendable,Encodable {
        case reading,unknownPort,unknownData,unchanged,range
        var code:Int {
            switch self {
            case .reading:return 1
            case .unknownPort:return 2
            case .unknownData:return 3
            case .unchanged:return 4
            case .range:return 5
            }
        }
    }
    let id:FleetBinding
    let round,afterOrdinal:Int
    let result:Result
    let celsius:Int?
    let elapsedUS:Int
    let words:[UInt64]
    static func token(_ round:Int)->UInt64? {
        guard round>0,UInt32(exactly:round) != nil else {return nil}
        return UInt64(PXIeTemperatureTag)<<32 | UInt64(round)
    }
    static var invalid:ScopeError {ScopeError("Invalid board temperature receipt or recovery failed")}
    init(_ data:[UInt64],id:FleetBinding,round:Int,afterOrdinal:Int)throws {
        func lo(_ i:Int)->Int {Int(data[i]&0xffffffff)}
        func hi(_ i:Int)->Int {Int(data[i]>>32)}
        func known(_ x:Int)->Bool {x>>8==0 || x>>8==0x012a00 || x>>8==0x812a00}
        guard id.valid,data.count==12,data[0]==UInt64(PXIeStampAPI),data[1]==id.registryID,
              let token=Self.token(round),data[2]==token,lo(3)==0,
              data[8]<50_000,data[9]==0x100000001,lo(10)==1,
              lo(11)==0x544d5031,hi(11)==afterOrdinal else {throw Self.invalid}
        let before=lo(4),reply=hi(4),last=lo(5),pre=lo(6),post=hi(6),writes=hi(7)
        guard (1...256).contains(pre),(0...256).contains(post),writes<=1,
              lo(7)==84+pre+post+writes,
              [before,reply,last].allSatisfy({$0&0x40000000==0}) else {throw Self.invalid}
        let status:Result,raw=last&255
        if !known(before) {
            guard post==0,writes==0,reply==0,last==0 else {throw Self.invalid}
            status = .unknownPort
        } else {
            guard post>0,writes==1,data[8]>=50 else {throw Self.invalid}
            if reply != last || !known(last) {status = .unknownData}
            else if post==1 && before==last {status = .unchanged}
            else if !(1...125).contains(raw) {status = .range}
            else {status = .reading}
        }
        guard hi(3)==status.code,hi(5)==(status == .reading ? raw:0),
              hi(10)==(status == .reading ? 1:0) else {throw Self.invalid}
        self.id=id
        self.round=round
        self.afterOrdinal=afterOrdinal
        result=status
        celsius=status == .reading ? raw:nil
        elapsedUS=Int(data[8])
        words=data
    }
    var published:[String:Int] {
        func lo(_ i:Int)->Int {Int(words[i]&0xffffffff)}
        func hi(_ i:Int)->Int {Int(words[i]>>32)}
        return ["Protocol":1,"Round":round,"Ordinal":afterOrdinal,"Failure":0,"Restored":1,
                "Result":result.code,"Available":celsius==nil ? 0:1,"C":celsius ?? 0,
                "Before":lo(4),"Reply":hi(4),"Last":lo(5),"Pre":lo(6),"Post":hi(6),
                "Reads":lo(7),"Writes":hi(7),"Elapsed":elapsedUS]
    }
    func matches(_ p:[String:Int])->Bool {
        p["PCICommand"]==0 && (p["LiveRefInFlight"] ?? 0)==0 && (p["LiveRefOrdinal"] ?? 0)==afterOrdinal &&
        published.allSatisfy {p["Temperature"+$0.key]==$0.value}
    }
    /// Re-validate both original driver receipts after decoding the host
    /// cache. No "current" temperature is extrapolated from either endpoint.
    struct Window:Codable,Sendable,Equatable {
        let start,end:[UInt64]
        func verify(_ id:FleetBinding,first:Int,through:Int)throws->RangeReport {
            guard start.count==12,first>0,through>=first,UInt32(exactly:through) != nil
            else {throw BoardTemperature.invalid}
            let n=Int(start[2]&0xffffffff)
            let a=try BoardTemperature(start,id:id,round:n,afterOrdinal:first-1)
            let b=try BoardTemperature(end,id:id,round:n+1,afterOrdinal:through)
            return RangeReport(start:a,end:b)
        }
    }
    struct RangeReport:Sendable,Equatable,Encodable {
        let start,end:BoardTemperature
        func delta(_ reading:BoardTemperature)->Int? {
            guard reading.id==end.id,reading.round>=end.round,reading.afterOrdinal>=end.afterOrdinal,
                  (reading.round != end.round || reading==end),
                  let now=reading.celsius,let then=end.celsius else {return nil}
            return now-then
        }
        var drift:Int? {
            guard let a=start.celsius,let b=end.celsius else {return nil}
            return b-a
        }
    }
}
