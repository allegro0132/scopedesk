import Foundation

/// The short screen and the long acquisition share one open connection.
/// Each row is a separate FIFO snapshot, never a continuous time series.
struct ADCSurvey:Sendable,Encodable {
    let screen:ADCTone
    let burst:ADCBurst?
    let trimsApplied=false
}

struct ADCBurst:Sendable,Encodable {
    struct Page:Sendable,Encodable {
        let words:[UInt64]
        let frames:[ADCTone.Frame]
    }
    let envelope:ADCTone
    let words:[UInt64]
    let pages:[Page]
    static let count=PXIeACBurstPages*PXIeToneFrames
    static var invalid:ScopeError {ScopeError("Invalid ADC burst, page order or release proof")}
    static func request(after screen:ADCTone)->UInt64? {
        guard screen.allSlotsCandidate,screen.words[2]>>32==UInt64(PXIeToneTag)
        else {return nil}
        return ADCTone.token(screen.round+1,extended:true)
    }
    init(_ h:[UInt64],payload:[UInt32],setup:ADCTone.Setup,screen:ADCTone,
         read:(Int)throws->([UInt64],[UInt32]))throws {
        func lo(_ i:Int)->Int {Int(h[i]&0xffffffff)}
        func hi(_ i:Int)->Int {Int(h[i]>>32)}
        guard let token=Self.request(after:screen),screen.id==setup.id,screen.tableSHA256==setup.digest,
              h.count==PXIeACBurstWords,h[2]==token,
              lo(16)==PXIeACBurstVersion,hi(16)==PXIeACBurstPages,lo(17)==Self.count,
              (4*Self.count...5*Self.count).contains(hi(17)),
              lo(18)==16*Self.count,hi(18)==PXIeToneBytes*PXIeACBurstPages
        else {throw Self.invalid}
        let base=try ADCTone(Array(h.prefix(PXIeToneWords)),payload:payload,setup:setup,
                            round:screen.round+1,afterOrdinal:screen.afterOrdinal,extended:true)
        guard lo(19)>=base.frames[5].atUS,hi(19)>=lo(19),hi(19)+600<=hi(9) else {throw Self.invalid}
        var blocks=[Page](),last=base.frames[5].atUS,writes=0
        for index in 1...PXIeACBurstPages {
            let (header,body)=try read(index)
            guard header.count==PXIeACPageWords,header[0]==UInt64(PXIeStampAPI),header[1]==setup.id.registryID,
                  header[2]==token,header[3]==UInt64(PXIeACBurstPages)<<32|UInt64(index),
                  header[5]==UInt64(PXIeACBurstVersion)<<32|UInt64(PXIeToneBytes) else {throw Self.invalid}
            let (frames,n)=try ADCTone.Frame.decode(body,from:last,until:hi(19))
            var low:UInt32=0,high:UInt32=0
            for word in body {low &+= word;high &+= low}
            guard header[6]==(UInt64(high)<<32 | UInt64(low)) else {throw Self.invalid}
            guard let a=frames.first,let b=frames.last,
                  header[4]==UInt64(b.atUS)<<32|UInt64(a.atUS),index>1 || a.atUS==lo(19)
            else {throw Self.invalid}
            last=b.atUS;writes+=n
            blocks.append(Page(words:header,frames:frames))
        }
        guard writes==hi(17),last==hi(19) else {throw Self.invalid}
        envelope=base
        words=h
        pages=blocks
    }
    var published:[String:Int] {
        var fields=envelope.published
        fields["Frames"]=Self.count+PXIeToneFrames
        fields["Writes",default:0]+=Int(words[17]>>32)
        fields["BurstFrames"]=Self.count
        fields["BurstReads"]=16*Self.count
        return fields
    }
    func matches(_ p:[String:Int])->Bool {
        p["ACBurstProtocol"]==PXIeACBurstVersion && p["PCICommand"]==0 &&
        (p["LiveRefInFlight"] ?? 0)==0 && (p["LiveRefOrdinal"] ?? 0)==envelope.afterOrdinal &&
        published.allSatisfy {p["Tone"+$0.key]==$0.value}
    }
}
