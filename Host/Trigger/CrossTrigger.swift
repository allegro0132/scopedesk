import Foundation

/// The raw burst report fixes both dimensions. Prior slow sessions remain
/// replayable, but the active client accepts only its own generation.
enum ReferenceLayout: Equatable {
    case divided, fullRate
    var stride:Int { self == .fullRate ? PXIeCrossStride : PXIeStreamStride }
    var divisor:Int { self == .fullRate ? PXIeCrossDivisor : PXIeStreamDivisor }
    static func forVersion(_ version:Int) -> Self { version>=82 ? .fullRate : .divided }
}

/// Monotonic host observations bracket an edge. They are not ADC timestamps.
struct ReferenceBurst: Codable,Equatable {
    let card,registryID:String
    let path,control,trace,times:[UInt64]
    let verified,source:Bool
    let history:[Int]
    let registerReads,registerWrites,elapsedUS:Int
    let busMasterRequested:Bool
    var layout:ReferenceLayout { trace.count==16 && trace[7]==1 ? .fullRate : .divided }

    init(card:String,id:String,path s:[UInt64],control v:[UInt64],trace t:[UInt64],times u:[UInt64],eventDMA:Bool=false) throws {
        guard ["A","B"].contains(card),[s,v,t,u].allSatisfy({ $0.count==16 }) else {
            throw ScopeError("Reference trigger report length or board mismatch")
        }
        self.card=card;registryID=id;path=s;control=v;trace=t;times=u
        busMasterRequested=(s[7]>>33)&1==1
        let layout:ReferenceLayout=t[7]==1 ? .fullRate : .divided
        let tx=card=="A"
        source=tx
        func lo(_ x:UInt64)->Int { Int(x&0xffffffff) }
        func hi(_ x:UInt64)->Int { Int(x>>32) }
        func word(_ x:UInt64)->[Int] { [lo(x),hi(x)] }
        func slot(_ j:Int)->Bool {
            let i=j*5
            let a=u[i], b=u[i+1], c=u[i+2], d=u[i+3], f=u[i+4]
            let raw=lo(s[14+j])
            guard a>0,a<=b,b<=c,c<=s[12],hi(s[14+j])==j,
                  raw>=64,raw<layout.stride-PXIeStreamGuard else {return false}
            if tx { return d>=b && d>=a && d-a>=8000 && f>=d && c>=f }
            return d==0 && f==0
        }
        let input=hi(s[1]), active=lo(s[3]), route=hi(s[3]), after=hi(s[4])
        let observed = [0x3c077,0x3c076]
        let armOK=tx || (active==0x10108 || (input==active && input != 0x4000)
                        || (input==2 && route==0 && observed.contains(active))) &&
            (after==input || after==0x4000 || (input==2 && observed.contains(after)))
        let pathOK=armOK && word(s[0])==[9,1] && lo(s[1])==0 && [0,2,0x4000].contains(input) &&
            s[2]==0 && [0,0x6000f].contains(route) && lo(s[4])==0 && lo(s[5])==0 &&
            word(s[6])==[2,2] && lo(s[7])==(tx ? 29 : 6) && hi(s[7])==(eventDMA ? 3 : 0)
        let modeOK=tx ? ([0,0x2322].contains(hi(s[5])) && s[8]<=s[10] && s[10]<=s[9] &&
            s[11]>=u[9] && s[11]<=s[12] && lo(s[13])>0 && lo(s[13])<hi(s[13]) && hi(s[13])<hi(v[2])) :
            (hi(s[5])==0xffffffff && s[10]==0 && s[11]==0 && s[13]==0)
        let fresh=tx ? (u[10]>0 && s[10]>=u[10] && s[10]-u[10]<100000 && u[9]>=u[10] && u[9]-u[10]<160000) : u[10]==0
        let dmaOK=eventDMA ? u[11]>=u[7] && u[12]>=u[11] && u[12]<=s[12] && (!tx || u[11]>=s[11]) : u[11]==0 && u[12]==0
        let parked = !tx && eventDMA && u[13]>=u[7] && u[14]>=u[13] &&
            u[14]-u[13]<110000 && u[14]<=u[11] && (1...550).contains(u[15])
        let timeOK=dmaOK && fresh && s[8]>0 && s[8]<=s[9] && s[9]<=u[0] && u[2]<=u[5] && s[12]>=s[8] &&
            s[12]-s[8]==v[3] && slot(0) && slot(1) && (parked || u[13...].allSatisfy({$0==0}))
        let reads=lo(v[2]),writes=hi(v[2]),polls=lo(v[7])
        elapsedUS=lo(v[3]); registerReads=reads; registerWrites=writes
        let idle=lo(t[4]),serial=hi(t[4]),config=lo(t[5])
        let counts=(3...320).contains(polls) && (3...384).contains(idle) && serial>=4 && config>=4 &&
            reads==(tx ? 107 : 105)+polls+idle+serial+config && writes==(tx ? 61 : 53)-(eventDMA ? 1 : 0)+2*(polls+idle) &&
            reads<=1100 && writes<=1700 && v[3]<350000
        let n=lo(t[9]), seq=t[10...13].flatMap(word)
        var states=[Int](), previous=0, mask=0, validSequence=(3...8).contains(n)
        for i in 0..<seq.count {
            let st=seq[i]&255, at=seq[i]>>8
            if i>=n { if seq[i] != 0 {validSequence=false}; continue }
            if ![3,5,6,10].contains(st) || at<=previous || at>polls || st==states.last {validSequence=false}
            if st<=10 {mask |= 1<<st}
            previous=at
            states.append(st)
        }
        history=states
        validSequence = validSequence && mask==hi(v[7]) && seq[0]>>8==1 && previous==polls &&
            states.first==hi(v[5]) && states.last==10 && states.filter({$0==5}).count==2
        let record=word(v[0])==[0,10] && word(v[1])==[0x7fff,1] && v[4]==0 &&
            lo(v[5])==1 && word(v[6])==[10,1] && (v[8]==0 || v[8]==4160) &&
            v[9]==2 && v[8]==v[10] && v[11]==2 && word(v[12])==[0xc03,layout.divisor] &&
            v[13]==0xd3 && word(v[14])==[65535,65535] && word(v[15]).allSatisfy({$0 & ~0x40000 == 0x402})
        let clean=lo(t[0])==hi(t[0]) && [0,4].contains(lo(t[0])) && [0,2].contains(lo(t[1])) &&
            lo(t[1])==lo(t[2]) && hi(t[1])==16 && [0xd3,0x13].contains(hi(t[2])) &&
            word(t[3])==[0x8e0,0x80000440] && hi(t[5])&3==2 &&
            word(t[6])==[PXIeRecordPoints,layout.stride] && t[7]==UInt64(layout.divisor) &&
            word(t[8])==[0xf004,tx ? 12 : 0] && hi(t[9])==(tx ? 2 : 0) && t[14]==0 && t[15]==0
        verified=pathOK && modeOK && timeOK && counts && validSequence && record && clean
    }
}

struct ReferencePair:Encodable {
    let a,b:ReferenceBurst
    let verified:Bool
    let observationWindowsUS:[UInt64]
    let referenceSource="PXI_Clk10"
    let triggerSource="A → PXI_Trig0 → B"
    let sampleSkewCalibrated=false
    let waveformsTransferred=false

    init(a:ReferenceBurst,b:ReferenceBurst) {
        self.a=a;self.b=b
        var ok=a.source && !b.source && a.layout==b.layout && a.registryID != b.registryID && a.verified && b.verified &&
            a.times[10]==b.times[0] && b.times[0]<=a.path[10] && a.path[11]>=b.times[7]
        var widths=[UInt64]()
        if ok {
            for i in [0,5] {
                let lower=b.times[i+1],upper=b.times[i+2]
                widths.append(upper-lower)
                if a.times[i+3]<lower || a.times[i+4]>upper || upper-lower>5000 { ok=false }
            }
        }
        observationWindowsUS=widths
        verified=ok
    }
}

