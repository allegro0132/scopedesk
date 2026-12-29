import Foundation

/// Short, independent front-panel test. No free-form route, period, level
/// or hold time can be passed to the driver. Success attests to release and
/// an idle board, not to a measurement at the far end of a cable.
struct PanelOutput:Sendable,Encodable,Equatable {
    enum Source:String,Sendable,Encodable,CaseIterable {
        case square="pfi1-1k"
        case reference="clk-out"
        var code:Int {self == .square ? 1:2}
        var label:String {self == .square ? "PFI 1 · 1 kHz":"CLK OUT · 10 MHz"}
    }
    enum End:String,Sendable,Encodable {
        case finished,stop,heartbeat
        var code:Int {self == .finished ? 1:(self == .stop ? 2:3)}
    }
    let id:FleetBinding
    let source:Source
    let round,afterOrdinal:Int
    let end:End
    let armed:Bool
    let elapsedUS,beganUS,activeUS,offUS:Int
    let words:[UInt64]
    static func token(_ source:Source,_ round:Int)->UInt64? {
        guard round>0,UInt32(exactly:round) != nil else {return nil}
        return (UInt64(PXIePanelOutputTag)|UInt64(source.code))<<32 | UInt64(round)
    }
    static var invalid:ScopeError {ScopeError("Panel output release could not be verified. Check the module before rewiring.")}
    init(_ data:[UInt64],id:FleetBinding,source:Source,round:Int,afterOrdinal:Int)throws {
        func lo(_ i:Int)->Int {Int(data[i]&0xffffffff)}
        func hi(_ i:Int)->Int {Int(data[i]>>32)}
        guard id.valid,data.count==Int(PXIePanelWords),data[0]==UInt64(PXIeStampAPI),data[1]==id.registryID,
              let token=Self.token(source,round),data[2]==token,lo(3)==0,
              let why=[End.finished,.stop,.heartbeat].first(where:{$0.code==hi(3)}),
              lo(4)==afterOrdinal,hi(4)<=200,lo(6)<=1,hi(6)==1,data[7]==0x100000001,
              data[8]<UInt64(PXIePanelOutputUS)+500_000,data[10]==0x100000001,
              data[11]==0x4f555432,data[14]<=UInt64(Int.max) else {throw Self.invalid}
        let emitted=lo(6)==1,square=source == .square
        if emitted {
            guard data[12]>0,data[13]>=data[12],data[14]>=data[13],data[13]-data[12]<=data[8],
                  data[14]-data[12]>=data[8],data[14]-data[12]<4_500_000,
                  (why != .finished || (data[8]>=UInt64(PXIePanelOutputUS) && hi(4)>0)),
                  (why != .heartbeat || data[8]>=500_000),
                  lo(9)==(square ? 0x10df:0x10db),hi(9)==0 || (square && hi(9)==0x130),
                  hi(5)==(square ? 5:2),lo(5)==104+5*(hi(4)+(square ? 1:0)) else {throw Self.invalid}
        } else {
            guard why == .stop,data[5]==99,hi(4)==0,data[8]==0,data[9]==0,data[12]==0,data[13]==0,data[14]==0 else {throw Self.invalid}
        }
        self.id=id
        self.source=source
        self.round=round
        self.afterOrdinal=afterOrdinal
        armed=emitted
        end=why
        elapsedUS=Int(data[8])
        beganUS=Int(data[12])
        activeUS=Int(data[13])
        offUS=Int(data[14])
        words=data
    }
    var published:[String:Int] {
        func lo(_ i:Int)->Int {Int(words[i]&0xffffffff)}
        func hi(_ i:Int)->Int {Int(words[i]>>32)}
        return ["Protocol":Int(PXIePanelVersion),"Round":round,"Source":source.code,"InFlight":0,"Ordinal":afterOrdinal,
                "Failure":0,"Released":1,"Restored":1,"End":end.code,"Elapsed":elapsedUS,"Polls":hi(4),
                "Began":beganUS,"Active":activeUS,"Off":offUS,"Reads":lo(5),"Writes":hi(5),"Clock":lo(9),"Echo":hi(9)]
    }
    func matches(_ p:[String:Int])->Bool {
        p["PCICommand"]==0 && (p["LiveRefInFlight"] ?? 0)==0 && (p["LiveRefOrdinal"] ?? 0)==afterOrdinal &&
        published.allSatisfy {p["PanelOutput"+$0.key]==$0.value}
    }
}
