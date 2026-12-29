import Foundation

/// One explicit, disconnected, idle-only qualification. A FIFO slot is not
/// a channel or a known physical ADC core. None of these data are trims.
struct ADCTone:Sendable,Encodable {
    struct Setup {
        let id:FleetBinding
        let digest:String
        let bias,cap:[Int]
        init(_ table:CalibrationReport,id:FleetBinding)throws {
            guard id.valid,table.verified,table.registryID=="0x"+String(id.registryID,radix:16),
                  let image=table.numeric,let hash=table.sha256 else {throw ADCTone.invalid}
            self.id=id
            digest=hash
            var b=[Int](),c=[Int]()
            try image.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                func u(_ at:Int)->UInt32 {UInt32(littleEndian:raw.loadUnaligned(fromByteOffset:at,as:UInt32.self))}
                func f(_ at:Int)->Double {Double(Float(bitPattern:u(at)))}
                for i in 0...1 {
                    let at=4*((26+3*i)*16+4),m=Int(u(8256+at)),k=Int(u(700+12*i))
                    let span=f(10176+at),z=f(12096+at),s=f(388+4*(38*i+4))
                    let target=Double(m)+(z-0.275)*s+0.5
                    guard (24576...40960).contains(m),(1...65535).contains(k),
                          (0.631...(0.631*1.5)).contains(span),abs(z)<=0.1*span,
                          (40000...60000).contains(s),(12000..<28001).contains(target)
                    else {throw ADCTone.invalid}
                    b.append(Int(target));c.append(k)
                }
            }
            bias=b;cap=c
        }
    }
    struct Frame:Sendable,Encodable {
        let atUS,armed,done,writes:Int
        let raw:[UInt32]
        static func decode(_ payload:[UInt32],from:Int,until:Int)throws->([Frame],Int) {
            guard payload.count==PXIeToneBytes/4 else {throw ADCTone.invalid}
            var f=[Frame](),writes=0,previous=from
            for i in 0..<PXIeToneFrames {
                let j=i*100
                let row=Frame(atUS:Int(payload[j]),armed:Int(payload[j+1]),done:Int(payload[j+2]),
                              writes:Int(payload[j+3]),raw:Array(payload[(j+4)..<(j+100)]))
                guard row.atUS>=previous,row.atUS<=until,row.armed&3 != 0,row.done&2 != 0,
                      row.armed != 0xffffffff,row.done != 0xffffffff,!row.raw.contains(UInt32.max),
                      row.writes==4 || (row.writes==5 && row.armed&3==1) else {throw ADCTone.invalid}
                previous=row.atUS
                writes+=row.writes
                f.append(row)
            }
            return (f,writes)
        }
        func samples(slot:Int)->[Double] {
            stride(from:slot,to:96,by:4).map {Double(Int((raw[$0]&1023)^512)-512)}
        }
    }
    struct Slot:Sendable,Encodable {
        let index:Int
        let priorDC,recoveredDC,controlRMS,selectedRMS,peakMHz:Double
        let peaks,explained:[Double]
        let clipped:Int
        let candidate:Bool
        static func mean(_ x:[Double])->Double {x.reduce(0,+)/Double(x.count)}
        static func energy(_ x:[Double])->Double {x.reduce(0){$0+$1*$1}}
        init(_ frames:[Frame],slot:Int) {
            index=slot
            let x=frames.map {$0.samples(slot:slot)}
            let dc=x.map(Self.mean)
            let centered=x.enumerated().map {i,row in row.map {$0-dc[i]}}
            let quiet=[0,1,6,7],signal=Array(centered[2...5])
            let noise=sqrt(quiet.reduce(0.0){$0+Self.energy(centered[$1])}/96)
            priorDC=(dc[0]+dc[1])/2
            recoveredDC=(dc[6]+dc[7])/2
            controlRMS=noise
            let powers=signal.map(Self.energy)
            let rms=sqrt(powers.reduce(0,+)/96)
            selectedRMS=rms
            clipped=x.joined().filter {$0 == -512 || $0 == 511}.count
            // Least squares with a free DC and phase for each of the four
            // captures. About the centre, cos - mean(cos) and sin are
            // orthogonal even with fractional periods and 24 samples.
            func fit(_ mhz:Double)->(score:Double,peak:[Double],fraction:[Double]) {
                let omega=2*Double.pi*mhz/1250
                let a=(0..<24).map {(Double($0)-11.5)*omega}
                let co=a.map {cos($0)},si=a.map {sin($0)},mu=Self.mean(co)
                let cc=co.map {$0-mu}
                let c2=Self.energy(cc),s2=Self.energy(si)
                var score=0.0,peak=[Double](),explained=[Double]()
                for (i,y) in signal.enumerated() {
                    var c=0.0,s=0.0
                    for j in 0..<24 {c+=cc[j]*y[j];s+=si[j]*y[j]}
                    let p=c*c/c2+s*s/s2
                    score+=p
                    peak.append(hypot(c/c2,s/s2))
                    explained.append(powers[i]>0 ? min(1,p/powers[i]):0)
                }
                return (score,peak,explained)
            }
            var best=140.0,estimate=fit(best)
            for mhz in stride(from:140.5,through:250,by:0.5) {
                let v=fit(mhz)
                if v.score>estimate.score {best=mhz;estimate=v}
            }
            let grid=best
            for step in -25...25 {
                let mhz=grid+Double(step)/100
                guard (140...250).contains(mhz) else {continue}
                let v=fit(mhz)
                if v.score>estimate.score {best=mhz;estimate=v}
            }
            peakMHz=best
            peaks=estimate.peak
            explained=estimate.fraction
            let low=estimate.peak.min() ?? 0,high=estimate.peak.max() ?? 0
            let baseline=quiet.allSatisfy {abs(dc[$0]-(dc[0]+dc[1]+dc[6]+dc[7])/4)<=max(5,noise*3)}
            candidate=clipped==0 && baseline && abs(best-193.7)<=3 &&
                rms>=max(16,8*noise) && low>=max(16,8*noise) && low>=0.8*high &&
                estimate.fraction.allSatisfy {$0>=0.95}
        }
    }
    let id:FleetBinding
    let tableSHA256:String
    let round,afterOrdinal,elapsedUS:Int
    let words:[UInt64]
    let frames:[Frame]
    let slots:[Slot]
    let allSlotsCandidate:Bool
    let trimsApplied=false
    static func token(_ n:Int,extended:Bool=false)->UInt64? {
        guard n>0,let n=UInt32(exactly:n) else {return nil}
        if extended && n<2 {return nil}
        return UInt64(extended ? PXIeACBurstTag:PXIeToneTag)<<32 | UInt64(n)
    }
    static var invalid:ScopeError {ScopeError("Invalid ADC tone table, receipt, FIFO frames or restoration")}
    init(_ h:[UInt64],payload:[UInt32],setup:Setup,round:Int,afterOrdinal:Int,extended:Bool=false)throws {
        func lo(_ i:Int)->Int {Int(h[i]&0xffffffff)}
        func hi(_ i:Int)->Int {Int(h[i]>>32)}
        guard h.count==PXIeToneWords,payload.count==PXIeToneBytes/4,
              h[0]==UInt64(PXIeStampAPI),h[1]==setup.id.registryID,
              let token=Self.token(round,extended:extended),h[2]==token,lo(3)==PXIeToneVersion,hi(3)==afterOrdinal,
              lo(4)==6,hi(4)==PXIeToneFrames,hi(5)==206800,(hi(5)..<1_000_000).contains(lo(5)),
              (336...3072).contains(lo(6)),hi(6)==72,lo(7)==70,hi(7)==31,hi(8)==0x088aaa22,
              [lo(10),hi(10)]==setup.bias,[lo(11),hi(11)]==setup.cap,
              (lo(12)==0 || lo(12)==2),lo(12)==hi(12),lo(13)==65535,hi(13)==65535,
              lo(14)==16,hi(14)==24579,lo(15)==PXIeToneBytes,hi(15)==1 else {throw Self.invalid}
        let (f,writes)=try Frame.decode(payload,from:107800,until:lo(5))
        guard writes==lo(8),lo(9)>=f[1].atUS+600,lo(9)<=f[2].atUS,
              hi(9)>=f[5].atUS+600,hi(9)<=f[6].atUS,lo(5)>=f[7].atUS+97800 else {throw Self.invalid}
        id=setup.id
        tableSHA256=setup.digest
        self.round=round
        self.afterOrdinal=afterOrdinal
        elapsedUS=lo(5)
        words=h;frames=f
        let result=(0..<4).map {Slot(f,slot:$0)}
        slots=result
        allSlotsCandidate=result.allSatisfy {$0.candidate}
    }
    var published:[String:Int] {
        ["Protocol":PXIeToneVersion,"InFlight":0,"Round":round,"Ordinal":afterOrdinal,"Failure":0,
         "FIFOFailure":0,"ErrorAt":0,"Observed":0,"Stage":6,"Frames":frames.count,"ElapsedUS":elapsedUS,
         "Latches":0x088aaa22,"Writes":72+frames.reduce(0){$0+$1.writes},"Restored":1,"OK":1]
    }
    func matches(_ p:[String:Int])->Bool {
        words[2]>>32==UInt64(PXIeToneTag) && (p["ToneBurstFrames"] ?? 0)==0 && (p["ToneBurstReads"] ?? 0)==0 &&
        p["PCICommand"]==0 && (p["LiveRefInFlight"] ?? 0)==0 && (p["LiveRefOrdinal"] ?? 0)==afterOrdinal &&
        published.allSatisfy {p["Tone"+$0.key]==$0.value}
    }
}
