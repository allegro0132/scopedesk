import Foundation

/// Identify the actual FIFO and full-rate DMA positions of a core with
/// the two independent data paths. No mapping is valid on another binding.
struct ADCMap:Encodable,Sendable {
    static var invalid:ScopeError {ScopeError("ADC core position, readback or capture sequence mismatch")}
    static func request(_ id:FleetBinding,_ step:Int)->LiveRefSettings? {
        guard (1...PXIeADCMapSteps).contains(step) else {return nil}
        return LiveRefSettings(id:id,input:1-(step-1)/8,rising:true,steps:-16,
                               points:65536,diagnostic:true,quarter:2)
    }
    static func token(_ step:Int)->UInt64? {
        guard (1...PXIeADCMapSteps).contains(step) else {return nil}
        return UInt64(PXIeADCMapTag)<<32 | UInt64(step)
    }
    struct Setup {
        let id:FleetBinding
        let digest:String
        let packed:[Int]
        init(_ table:CalibrationReport,id:FleetBinding)throws {
            guard id.valid,table.verified,table.registryID=="0x"+String(id.registryID,radix:16),
                  let image=table.numeric,let hash=table.sha256 else {throw ADCMap.invalid}
            self.id=id
            digest=hash
            packed=try image.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                func u(_ at:Int)->Int {Int(UInt32(littleEndian:raw.loadUnaligned(fromByteOffset:at,as:UInt32.self)))}
                return try (0..<4).map {core in
                    let base=18048+4*core
                    let o=u(base),g=u(base+96),p=u(base+192)
                    guard (128...895).contains(o),g<1024,p<1024 else {throw ADCMap.invalid}
                    return o | (g<<10) | (p<<20)
                }
            }
        }
    }
    struct Statistics:Encodable,Sendable {
        let mean,rms:Double
        let rails:Int
        init(_ samples:[Int])throws {
            guard !samples.isEmpty,samples.allSatisfy({(-512...511).contains($0)}) else {throw ADCMap.invalid}
            let n=Double(samples.count)
            mean=Double(samples.reduce(0,+))/n
            rms=sqrt(max(0,Double(samples.reduce(0){$0+$1*$1})/n-mean*mean))
            rails=samples.filter {$0 == -512 || $0 == 511}.count
        }
    }
    struct Receipt:Sendable,Encodable {
        let step,ordinal:Int
        let id:FleetBinding
        let tableSHA256:String
        let words:[UInt64]
        let fifo:[Statistics]
        let fifoWrites:Int
        init(_ data:[UInt64],setup:Setup,step:Int,ordinal:Int)throws {
            guard data.count==PXIeADCMapBytes/8,let tag=ADCMap.token(step),
                  let q=ADCMap.request(setup.id,step),ordinal>0,
                  data[0]==UInt64(PXIeStampAPI),data[1]==setup.id.registryID,
                  data[2]==tag,data[3]==(try q.request(ordinal)) else {throw ADCMap.invalid}
            func lo(_ index:Int)->Int {Int(data[index]&0xffffffff)}
            func hi(_ index:Int)->Int {Int(data[index]>>32)}
            let core=(step-1)/4,delta=[0,128,-128,0][(step-1)%4]
            guard lo(4)==PXIeADCMapVersion,hi(4)==PXIeADCMapBytes,
                  lo(5)==core,hi(5)==Int(UInt32(truncatingIfNeeded:delta)),
                  (1..<100000).contains(lo(6)),hi(6)==91,hi(7)==PXIeADCMapFrames else {throw ADCMap.invalid}
            let change=delta==0 ? 0:1
            for (i,j) in [8,20].enumerated() {
                let polls=hi(j+2),ready=hi(j+1),reads=lo(j+2)
                let selected=hi(j+3)&15
                let marks=(change<<core)<<4 | 0xff00
                guard selected<=4,selected==hi(11)&15,hi(j+3)==(marks|selected),lo(j+3)==0x6003,
                      change==1 ? (2...129).contains(polls):polls==0,
                      lo(j)==156+change*11+polls*3,hi(j)==92+ready+reads,hi(j)<=3072,
                      (500..<100000).contains(lo(j+1)),ready>=202+change*12+polls*4,
                      ready<=2600,reads==46+change+polls else {throw ADCMap.invalid}
                for k in 0..<4 {
                    let old=setup.packed[k],new=old+(k==core ? delta:0)
                    guard lo(j+4+k)==(i==0 ? old:new),hi(j+4+k)==(i==0 ? new:old),
                          lo(j+8+k)==0x70007,hi(j+8+k)==(k==core ? change*8:0)
                    else {throw ADCMap.invalid}
                }
            }
            var slots=[[Int]](repeating:[],count:4),previous=0,writes=0
            for i in 0..<PXIeADCMapFrames {
                let j=PXIeADCMapWords+i*50
                let t=lo(j),armed=hi(j),done=lo(j+1),n=hi(j+1)
                guard t>=previous,t<=lo(6),armed != 0xffffffff,done != 0xffffffff,
                      armed&3 != 0,done&2 != 0,n==4 || (n==5 && armed&3==1) else {throw ADCMap.invalid}
                writes+=n;previous=t
                for k in 0..<96 {
                    let p=j+2+k/2
                    let v=k%2==0 ? lo(p):hi(p)
                    guard v != 0xffffffff else {throw ADCMap.invalid}
                    slots[k%4].append(((v&1023)^512)-512)
                }
            }
            guard writes==lo(7) else {throw ADCMap.invalid}
            fifoWrites=writes
            fifo=try slots.map {try Statistics($0)}
            words=Array(data.prefix(PXIeADCMapWords))
            self.step=step;self.ordinal=ordinal
            self.id=setup.id;tableSHA256=setup.digest
        }
        var published:[String:Int] {
            ["Protocol":PXIeADCMapVersion,"InFlight":0,"Ordinal":ordinal,"Step":step,"Stage":5,
             "FIFOFailure":0,"TrimFailure":0,"FailedAt":0,"Frames":PXIeADCMapFrames,
             "Writes":fifoWrites,"Restored":1,"OK":1]
        }
        func matches(_ p:[String:Int])->Bool {
            p["PCICommand"]==0 && p["LiveRefInFlight"]==0 && p["LiveRefOrdinal"]==ordinal &&
            p["LiveRefVerifiedThrough"]==ordinal && published.allSatisfy {p["ADCMap"+$0.key]==$0.value}
        }
    }
    struct Measurement:Encodable,Sendable {
        let receipt:Receipt
        let dma:[Statistics]
        let reference:UInt64
        init(_ receipt:Receipt,reference:UInt64,samples:Data)throws {
            guard reference>0,reference<1<<61,samples.count==65536*4 else {throw ADCMap.invalid}
            self.receipt=receipt;self.reference=reference
            // Use four disjoint blocks of the settled pre-trigger plateau.
            // In particular do not include the other input's generated edge.
            dma=try samples.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                try (0..<4).map {lane in
                    var codes=[Int]()
                    codes.reserveCapacity(12288)
                    for first in [1024,4096,7168,10240] {
                        for k in first..<(first+3072) {
                            let w=raw.loadUnaligned(fromByteOffset:k*8+2*lane,as:Int16.self)
                            let v=Int(Int16(littleEndian:w))
                            guard v&63==0 else {throw ADCMap.invalid}
                            codes.append(v>>6)
                        }
                    }
                    return try Statistics(codes)
                }
            }
        }
    }
    struct Response:Sendable,Encodable {
        let position:Int
        let span,leak,drift:Double
        static func measure(_ rows:[[Statistics]])->Self? {
            guard rows.count==4,rows.allSatisfy({$0.count==4 && $0.allSatisfy {$0.rails==0 && $0.rms<=16}})
            else {return nil}
            let span=(0..<4).map {rows[1][$0].mean-rows[2][$0].mean}
            guard let best=(0..<4).max(by:{abs(span[$0])<abs(span[$1])}) else {return nil}
            let scale=abs(span[best]),leak=(0..<4).filter {$0 != best}.map {abs(span[$0])}.max() ?? 0
            let drift=(0..<4).map {abs(rows[3][$0].mean-rows[0][$0].mean)}.max() ?? 0
            let base=(rows[0][best].mean+rows[3][best].mean)/2
            let up=rows[1][best].mean-base,down=rows[2][best].mean-base
            guard (4...192).contains(scale),scale>=4*leak,drift<=min(4,0.25*scale),
                  up*down<0,abs(up+down)<=scale*0.25 else {return nil}
            return Self(position:best,span:span[best],leak:leak,drift:drift)
        }
    }
    struct Position:Sendable,Encodable {
        let core:Int
        let fifo,dma:Response?
        var matched:Bool {
            guard let fifo,let dma else {return false}
            return dma.position/2==core/2 && fifo.span*dma.span>0 &&
                abs(fifo.span-dma.span)<=max(2,0.25*abs(dma.span))
        }
    }
    let id:FleetBinding
    let tableSHA256:String
    let measurements:[Measurement]
    let positions:[Position]
    let identified:Bool
    let trimsApplied=false

    init(_ rows:[Measurement],setup:Setup)throws {
        guard rows.count==PXIeADCMapSteps else {throw Self.invalid}
        for (i,row) in rows.enumerated() {
            let r=row.receipt
            guard r.id==setup.id,r.tableSHA256==setup.digest,r.step==i+1,
                  r.ordinal==rows[0].receipt.ordinal+i,r.words[1]==setup.id.registryID,
                  (0..<4).allSatisfy({Int(r.words[12+$0]&0xffffffff)==setup.packed[$0]}),
                  i==0 || row.reference != rows[i-1].reference else {throw Self.invalid}
        }
        self.id=setup.id;tableSHA256=setup.digest;measurements=rows
        let p=(0..<4).map {core in
            let group=rows[(4*core)..<(4*core+4)]
            return Position(core:core,fifo:Response.measure(group.map {$0.receipt.fifo}),
                            dma:Response.measure(group.map {$0.dma}))
        }
        positions=p
        identified=p.allSatisfy {$0.matched} && Set(p.compactMap {$0.fifo?.position}).count==4 &&
            Set(p.compactMap {$0.dma?.position}).count==4
    }
}
