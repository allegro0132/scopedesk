import Foundation

/// All four converter cores on one input, nominally 200 ps apart, for
/// one held record or one bounded Multi-Record session. The driver switches the converter, loads the factory adjustment
/// of that mode and always realigns the two-input mode before it returns.
/// NI specifies 2.5 GS/s for the 5160. The input filter limits bandwidth.
struct OneChannel:Equatable,Sendable,Encodable {
    static let hz=5_000_000_000.0,sampleNS=0.2
    // Provisional DMA column order. A converter timing diagram alone
    // cannot prove the order delivered by a particular FPGA image.
    static let order=[0,2,1,3]
    let input:Int
    init?(_ input:Int) {
        guard input==0 || input==1 else {return nil}
        self.input=input
    }
    var mode:Int {input==0 ? 8:10}
    func key(_ mhz:UInt32)->UInt32 {pxieLiveOneKey(UInt32(input),mhz)}
    /// Byte offset of a sample in time order. Four samples per group.
    static func offset(_ index:Int)->Int {index/4*8+2*order[index%4]}

    /// A converter test pulse must reach all lanes in one transfer group.
    /// Otherwise their samples belong to different 800 ps intervals.
    static func aligned(_ lanes:Int)->Bool {
        let group=lanes&255
        return group<11 && lanes==group*0x01010101
    }
    static func supported(_ p:[String:Int])->Bool {
        p["OneChannelProtocol"]==Int(PXIeLiveOneProtocol) && (p["LivePhaseActive"] ?? 0)==0
    }
    static func supportsRing(_ p:[String:Int])->Bool {
        supported(p) && p["OneRecordProtocol"]==Int(PXIeOneRecordProtocol) &&
            p["MultiRecordProtocol"]==Int(PXIeRecordRingProtocol) &&
            p["MultiRecordPolicyProtocol"]==Int(PXIeRecordRingPolicyProtocol) &&
            p["MultiRecordDepthProtocol"]==Int(PXIeRecordRingDepthProtocol) &&
            p["MultiRecordGroupProtocol"]==Int(PXIeRecordGroupProtocol) &&
            RecordRing.Memory(p) == .mib2048
    }
    func verifiedCapture(_ p:[String:Int],_ key:UInt32,streaming:Bool=false)->Bool {
        let stopped=streaming && p["MultiRecordEnd"]==RecordRing.Summary.End.cancelled.rawValue &&
            p["MultiRecordFault"]==0 && p["MultiRecordProof"]==PXIeRecordRingIdleProof && p["MultiRecordRestored"]==1 &&
            ["Arms","Triggers","Published","Overwritten","Discarded"].allSatisfy {p["MultiRecord"+$0]==0}
        guard let elapsed=p["OneChannelElapsed"],let capture=p["OneChannelCaptureUS"],
              capture>0 || (capture==0 && stopped),elapsed>0,elapsed>=capture,(p["OneChannelStreaming"] ?? 0)==(streaming ? 1:0),
              streaming ? (elapsed-capture<12_000_000 && p["MultiRecordIO"]==Int(key)):
                  (elapsed<12_000_000 && capture<6_500_000) else {return false}
        return p["OneChannelKey"]==Int(key) && p["OneChannelMode"]==mode && p["PCICommand"]==0 &&
            p["OneChannelRestored"]==1 && ClockCheck.Realignment.valid(p,"OneChannelPost") &&
            p["OneChannelVerified"]==1 && p["OneChannelStatus"]==0 &&
            ClockCheck.Realignment.valid(p,"OneChannelPre") &&
            p["OneChannelStage"]==4 && p["OneChannelHomeStage"]==4 &&
            p["OneChannelError"]==0 && p["OneChannelHomeError"]==0 &&
            Self.aligned(p["OneChannelLanes"] ?? -1)
    }

    /// The text form of one request, as the command line gives it.
    struct Request {
        let settings:LiveRefSettings
        let file:URL
        let toneHz:Double?
        init?(_ args:[String],id:FleetBinding) {
            guard (12...13).contains(args.count),let one=["ch0":0,"ch1":1][args[4]].flatMap(OneChannel.init),
                  let trigger=["0":0,"1":1][args[5]],["rising","falling"].contains(args[6]),
                  let mv=Double(args[7]),abs(mv)<=250,(mv/2.5).rounded()*2.5==mv,
                  let samples=Int(args[8]),LiveRefSettings.sizes.contains(where:{2*$0==samples}),
                  let quarter=["pre25":1,"pre50":2,"pre75":3][args[9]],
                  let band=["band20":20,"band175":175,"band300":300][args[10]],!args[11].isEmpty else {return nil}
            var tone:Double?
            if args.count==13 {
                // Below 32768 samples a core has too few points for the fit.
                guard let mhz=Double(args[12]),(2...500).contains(mhz),samples>=32768 else {return nil}
                tone=mhz*1e6
            }
            var io=LiveRefIO(oneChannel:one)
            io.bandMHz=band==20 ? nil:UInt32(band)
            let s=LiveRefSettings(id:id,input:trigger,rising:args[6]=="rising",steps:Int(mv/2.5),points:samples/2,
                                  hold:true,quarter:quarter,io:io)
            guard s.choice != nil else {return nil}
            settings=s;file=URL(fileURLWithPath:args[11]);toneHz=tone
        }
    }
    /// Time from the trigger, voltage, and the raw code with its core. The
    /// scale is from a factory row that NI does not specify for this rate.
    func csv(_ frame:LiveRefFrame)->String {
        guard frame.settings.io.oneChannel==self else {return ""}
        let mv=frame.millivolts(input),scale=frame.scales[input]
        var text="time_ns,CH\(input)_mV,code,core\n"
        text.reserveCapacity(40*mv.count)
        for (i,v) in mv.enumerated() {
            let code=Int(((v-scale.zeroMV)/scale.mvPerCode).rounded())
            text+=String(format:"%.4f,%.4f,%d,",frame.timeNS(i),v,code)+Cores.names[frame.columnOrder[(frame.firstPhase+i)%4]]+"\n"
        }
        return text
    }

    // Internal only. A separate binding and registry check is required
    // before this result can be described as safe to the user.
    struct Unarmed:Error {let words:[UInt64]}

    enum Failure:LocalizedError,Equatable {
        case unsupported,lanes(Int),refused(stage:Int,fault:Int),stopped(String)
        var restored:Bool {self != .unsupported}
        var errorDescription:String? {
            switch self {
            case .unsupported:
                return L("Single-input 5 GS/s requires a compatible driver and an idle, prepared module.")
            case .lanes(let code):
                return L("ADC columns are in different transfer groups (0x{0}). No record accepted. Both inputs restored.",
                         String(code,radix:16))
            case .stopped(let code):
                return L("5 GS/s acquisition stopped ({0}). Both inputs restored.",code)
            case .refused(let stage,let fault):
                return L("ADC alignment failed at stage {0} (fault {1}). No trigger armed. Both inputs restored.",stage,fault)
            }
        }
    }
    static func isRefusal(_ reply:[UInt64])->Bool {
        reply.count==16 && reply[0]==UInt64(PXIeStampAPI) && reply[15]==UInt64(PXIeLiveOneTag)
    }
    /// The converter failed its own alignment before any trigger was armed.
    func refusal(_ reply:[UInt64],id:FleetBinding,key:UInt32)throws->Failure {
        func lo(_ n:Int)->Int {Int(reply[n]&0xffffffff)}
        func hi(_ n:Int)->Int {Int(reply[n]>>32)}
        guard Self.isRefusal(reply),reply[1]==id.registryID,lo(2)==Int(key),hi(2)==mode,
              (1...8).contains(lo(3)),hi(3)==4,reply[11]==0,lo(14)==1,hi(14)==0,
              reply[12]>0,reply[12]<12_000_000,reply[12]>=UInt64(lo(5)+hi(5)),lo(7)<=4,
              ClockCheck.Realignment(hi(4),hi(5)) != nil,lo(9)==4,hi(9)==0 else {throw LiveRefFrame.invalid}
        return .refused(stage:lo(7),fault:lo(3))
    }

    /// A streaming refusal is only clean if neither the record journal
    /// nor the reference selector was consumed. Match this method's exact
    /// scalar reply to the post-call properties on the same binding.
    func restoredRefusal(_ words:[UInt64],id:FleetBinding,key:UInt32,ordinal:Int,
                         before:[String:Int],after p:[String:Int])throws->Failure {
        let cause=try refusal(words,id:id,key:key)
        func lo(_ n:Int)->Int {Int(words[n]&0xffffffff)}
        func hi(_ n:Int)->Int {Int(words[n]>>32)}
        guard ordinal>0,(before["LiveRefOrdinal"] ?? 0)==ordinal-1,
              ["LiveRefReference","LiveRefOrdinal","LiveRefVerifiedThrough","LiveRefIO","LiveRefBatch","RollingRound"]
                  .allSatisfy({before[$0]==p[$0]}),
              p["MultiRecordIO"]==Int(key),p["MultiRecordOrdinal"]==ordinal,p["MultiRecordRestored"]==1,
              p["OneChannelStreaming"]==1,p["OneChannelKey"]==Int(key),p["OneChannelMode"]==mode,
              p["OneChannelRestored"]==1,p["OneChannelElapsed"]==Int(words[12]),
              p["OneChannelStatus"]==lo(3),p["OneChannelHomeStage"]==4,
              p["OneChannelPreAlignment"]==lo(4),p["OneChannelPostAlignment"]==hi(4),
              p["OneChannelPreAlignUS"]==lo(5),p["OneChannelPostAlignUS"]==hi(5),
              p["OneChannelLanes"]==lo(6),p["OneChannelHomeLanes"]==hi(6),
              p["OneChannelStage"]==lo(7),p["OneChannelError"]==hi(7),
              p["OneChannelAt"]==lo(13),p["OneChannelValue"]==hi(13),
              ["PCICommand","LiveRefInFlight","MultiRecordInFlight","MultiRecordEnd","MultiRecordFault",
               "MultiRecordProof","MultiRecordCommitted","MultiRecordArms","MultiRecordTriggers",
               "MultiRecordPublished","MultiRecordOverwritten","MultiRecordDiscarded","MultiRecordTransfers",
               "QuadReferenceTag","QuadReferenceSelected","QuadReferenceReleased",
               "OneChannelVerified","OneChannelCaptureUS","OneChannelHomeError"].allSatisfy({p[$0]==0})
        else {throw LiveRefFrame.invalid}
        if lo(7)==4,hi(7)==0,lo(3)==5 {
            guard ClockCheck.Realignment.valid(p,"OneChannelPre"),!Self.aligned(lo(6))
            else {throw LiveRefFrame.invalid}
            return .lanes(lo(6))
        }
        return cause
    }

    /// Statistics of each core, and its delay when a tone was applied. This
    /// is measured on the separate cores before they are combined, so it
    /// tests the sampling order instead of assuming it.
    struct Cores:Encodable,Sendable {
        struct Core:Encodable,Sendable {
            let core:String
            let meanCode,rmsCode:Double
            let expectedPS:Double
            let delayPS,gain:Double?
        }
        let cores:[Core]
        let toneHz:Double?
        let orderConfirmed:Bool?
        var worstPS:Double? {
            let error=cores.compactMap {c in c.delayPS.map {abs($0-c.expectedPS)}}
            return error.count==4 ? error.max():nil
        }
        static let names=["A","B","C","D"],expected=[0.0,400,200,600]

        init(_ frame:LiveRefFrame,toneHz:Double?)throws {
            guard frame.hit,frame.settings.io.oneChannel != nil,frame.bytes.count%8==0 else {throw LiveRefFrame.invalid}
            let data=frame.bytes.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                (0..<4).map {column in
                    stride(from:2*column,to:raw.count,by:8).map {
                        Double(Int16(littleEndian:raw.loadUnaligned(fromByteOffset:$0,as:Int16.self))>>6)
                    }
                }
            }
            try self.init(data,toneHz:toneHz)
        }
        init(_ data:[[Double]],toneHz nominal:Double?)throws {
            guard data.count==4,let n=data.first?.count,n>0,data.allSatisfy({$0.count==n}) else {throw LiveRefFrame.invalid}
            let means=data.map {$0.reduce(0,+)/Double(n)}
            let rms=zip(data,means).map {x,m in sqrt(x.reduce(0) {$0+($1-m)*($1-m)}/Double(n))}
            var delay=[Double?](repeating:nil,count:4),gain=delay
            var hz:Double?
            if let nominal {
                // One core alone fixes the frequency. No combined record is
                // used, because a wrong order would also create images.
                let f=try InterleaveDSP.carrier(data[0],nominal)
                hz=f
                let tone=zip(data,means).map {x,m -> InterleaveDSP.IQ in
                    var i=0.0,q=0.0
                    for k in 0..<n {
                        let w=FFTWindow.hann.weight(k,count:n)*(x[k]-m)
                        let a=2*Double.pi*f*(Double(k)/InterleaveDSP.groupHz)
                        i+=w*cos(a);q-=w*sin(a)
                    }
                    return .init(i:i,q:q)
                }
                let period=1e12/f
                for k in 0..<4 {
                    let angle=InterleaveDSP.wrap(tone[k].angle-tone[0].angle)
                    var ps=angle*period/(2*Double.pi)
                    while ps < -period/4 {ps+=period}
                    delay[k]=ps
                    gain[k]=sqrt(tone[k].power/tone[0].power)
                }
            }
            toneHz=hz
            cores=(0..<4).map {Core(core:Self.names[$0],meanCode:means[$0],rmsCode:rms[$0],
                                    expectedPS:Self.expected[$0],delayPS:delay[$0],gain:gain[$0])}
            // Half of one 200 ps step separates the possible orders.
            orderConfirmed=hz==nil ? nil:zip(delay,Self.expected).allSatisfy {abs(($0 ?? .infinity)-$1)<100}
        }
    }
}
