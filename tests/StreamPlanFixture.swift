import Foundation

/// Only the virtual backplane test emits this exact sequence of front ends.
func streamPlanFixtures(_ url:URL,bulk:Bool=false) throws -> [StreamFrontPlan] {
    let binary=try Data(contentsOf:url)
    var index=0
    func words(_ n:Int)->[UInt64] {
        defer {index+=n*8}
        return FullAnalogAudit.words(binary,index,n)
    }
    var plans=[StreamFrontPlan]()
    let spans=bulk ? [1000]:[10000,1000,10000,10000,1000,50,5000,1000,2000,50000,50,1000,2000]
    let bands=[20,300,175,300,300,20,300,175,300,20,300,175,300]
    for i in spans.indices {
        let name=i==3 || i==8 || i==12 ? "B":"A"
        let id:UInt64=i>=11 ? UInt64(0x721+i-11):i>=9 ? 456:i>=7 ? UInt64(0x721+i-7):(i<2 || i>=4 ? 456:UInt64(0x721+i-2))
        let table=try CalibrationReport(card:name,entry:id,meta:words(16)) {_,n in words(n/8)}
        let p=TomicProfile(table,card:name,registryID:table.registryID)!
        let trim=try TomicTrimReport(profile:p,meta:words(16))
        let other=i<9 ? nil:TomicFrontPreset(rangeMV:[2000,5000,50000,100][i-9],bandMHz:[300,175,20,175][i-9])
        let setting=p.qualified(TomicFrontPreset(rangeMV:spans[i],bandMHz:bands[i],second:other))!
        let front=try AnalogReport(test:.front,profile:setting,meta:words(16),words:words(PXIeAnalogBytes/8))
        let plan=StreamFrontPlan(binding:id==456 ? id:id-16,table:table,trim:trim,front:front)
        _=try plan.qualified()
        plans.append(plan)
    }
    precondition(index==binary.count)
    return plans
}
