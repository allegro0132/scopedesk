import Foundation

/// A bounded receive-only wait. Zero readbacks are explicitly distinguished
/// from verified echo. Silence alone is never evidence of trigger reception.
struct TriggerWait:Encodable {
    let card,registryID:String
    let path,control,trace:[UInt64]
    let verified,readbackConfirmed:Bool
    let elapsedUS,registerReads,registerWrites:Int
    let polls,stablePosition:Int
    let positions,observedUS:[Int]
    let sharedTriggerVerified=false
    let busMasterRequested=false

    static func prior(_ p:[String:Int]) -> Bool {
        p["ListenReady"]==1 && p["ListenFailure"]==0 && p["ListenStage"]==7 &&
        p["ListenFlags"]==0x7c7f && p["ListenRestored"]==1 && p["ListenIdle"]==1 &&
        p["ListenStopped"]==65535 && p["ListenPoints"]==4
    }
    init(card:String,id:String,path s:[UInt64],control v:[UInt64],trace t:[UInt64]) throws {
        guard ["A","B"].contains(card),s.count==16,v.count==16,t.count==16 else {
            throw ScopeError("Trigger input report length or board mismatch")
        }
        func lo(_ x:UInt64)->Int { Int(x&0xffff_ffff) }
        func hi(_ x:UInt64)->Int { Int(x>>32) }
        func both(_ x:UInt64)->[Int] { [lo(x),hi(x)] }
        self.card=card;registryID=id;path=s;control=v;trace=t
        elapsedUS=lo(v[3]);registerReads=lo(v[2]);registerWrites=hi(v[2])
        polls=lo(v[7]);stablePosition=lo(v[10])
        positions=s[8...11].map(hi)
        observedUS=s[8...11].map(lo)
        readbackConfirmed=both(s[3])==[0x10108,0x6000f]
        let input=hi(s[1]),route=lo(s[2])
        func status(_ value:Int,_ mux:Int)->Bool {
            input==2 && route==0 && mux==0 && [0x3c076,0x3c077].contains(value)
        }
        let active=status(lo(s[3]),hi(s[3])) ||
            (lo(s[3])==0x10108 || [0,2].contains(input) && lo(s[3])==input) &&
            (hi(s[3])==0x6000f || route==0 && hi(s[3])==0)
        let safe=active && lo(s[1])==0 && hi(s[2])==0 && lo(s[4])==0 &&
            [0,2,0x4000].contains(input) && [0,15].contains(route) &&
            ([input,0x4000].contains(hi(s[4])) || status(hi(s[4]),lo(s[5]))) &&
            both(s[5])==[route,4] && both(s[7])==[0x10108,0x6000f] && s[12...].allSatisfy({$0==0})
        var moving=true
        for i in 0..<4 {
            if positions[i]<64 || positions[i]>=PXIeStreamStride-PXIeStreamGuard || observedUS[i]>=30000 ||
                i>0 && (positions[i]<=positions[i-1] || observedUS[i]<observedUS[i-1]+1900) { moving=false }
        }
        let idle=lo(t[4]),serial=hi(t[4]),config=lo(t[5])
        let counted=(4...131).contains(polls) && (3...384).contains(idle) && serial>=4 && config>=4 &&
            registerReads==116+polls+idle+serial+config && registerWrites==55+2*(polls+idle) &&
            registerReads<=1100 && registerWrites<=1000 && elapsedUS<150000 && elapsedUS>=observedUS[3]
        let history=polls==4 ?
            (both(v[5])==[1,5] && hi(v[7])==32 && t[9]==1 && t[10]==0x105) :
            (both(v[5])==[1,3] && hi(v[7])==40 && t[9]==2 && both(t[10])==[0x103,(polls-3)*256+5])
        let stopped=both(v[6])==[5,1] && v[8]==v[10] && v[9]==0 && v[11]==0 &&
            v[10]<UInt64(PXIeStreamStride) && stablePosition>=positions[3] && hi(v[12])==PXIeStreamDivisor &&
            lo(v[12])==hi(s[6]) && !both(s[6]).contains(where:{ $0&256 != 0 }) &&
            v[13]==0xd3 && both(v[14])==[65535,65535] && both(v[15]).allSatisfy({$0 & ~0x40000 == 0x402})
        let clean=lo(t[0])==hi(t[0]) && [0,4].contains(lo(t[0])) && [0,2].contains(lo(t[1])) &&
            lo(t[1])==lo(t[2]) && hi(t[1])==16 && [0xd3,0x13].contains(hi(t[2])) &&
            both(t[3])==[0x8e0,0x80000440] && hi(t[5])&3==2 && both(t[6])==[2048,PXIeStreamStride] &&
            t[7]==UInt64(PXIeStreamDivisor) && t[8]==0xf004 && t[11...].allSatisfy({ $0==0 })
        verified=both(s[0])==[7,1] && both(v[0])==[0,10] && both(v[1])==[0x7c7f,1] && hi(v[3])==0 &&
            v[4]==0 && safe && moving && counted && history && stopped && clean
    }
}
