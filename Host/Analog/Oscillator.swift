import Foundation

/// Each receipt follows a complete signed four-record acquisition and
/// belongs to that card's *last* event. The DAC code is a command shadow,
/// never presented as analog readback or a measured time offset.
struct OscillatorReceipt:Codable,Equatable,Sendable {
    static let firstVersion=Int(PXIeApertureAPI)-0x51600000+5
    static var invalid:ScopeError {ScopeError("Clock control readback disagrees with board calibration, reference counts or PLL lock state")}
    let words:[UInt64]
    let card:String
    let registryID:String
    let tableSHA256:String
    let step,requestedFS,prior,code,zero,stepAS:Int
    let reference:UInt64
    let reads,writes,readyPolls,elapsedUS:Int

    static func wire(card:String,step:Int,requestedFS:Int) throws -> UInt64 {
        guard ["A","B"].contains(card),(1...4).contains(step),(-200000...200000).contains(requestedFS),
              (card=="A" || step==1 || step==4) ? requestedFS==0 : step==3 || requestedFS==100000
        else {throw invalid}
        return (UInt64(PXIeClockAlignTag)|UInt64(step))<<32 | UInt64(200000+requestedFS)
    }

    static func target(_ phase:TomicClockPhase,current:Int,fs:Int) throws -> Int {
        guard (10000...30000).contains(phase.stepAS),(-200000...200000).contains(fs),
              0<phase.zero,phase.zero<65535 else {throw invalid}
        let limit=phase.zero+Int((400e6/Double(phase.stepAS)).rounded())
        guard limit<65535 else {throw invalid}
        if current==0 {
            guard fs==0 else {throw invalid}
            return phase.zero
        }
        guard (phase.zero...limit).contains(current) else {throw invalid}
        if fs==0 {return current}
        let sum=Double(current-phase.zero)*Double(phase.stepAS)+Double(fs)*1000
        let t=sum-floor(sum/400e6)*400e6
        return phase.zero+Int((t/Double(phase.stepAS)).rounded())
    }

    init(_ v:[UInt64],table:CalibrationReport,reference:UInt64,step:Int,previous:Int,fs:Int) throws {
        guard table.valid(for:.fastArchive(fixture:false)),table.version>=Self.firstVersion,
              let numeric=table.numeric,let phase=TomicClockPhase(numeric:numeric),let hash=table.sha256,
              let identity=UInt64(table.registryID.dropFirst(2),radix:16),identity>0,
              (step==1)==(previous==0),reference>0,reference<=JointSeriesPass.mask,
              v.count==16,v[0]==0x51600000+UInt64(table.version-5),v[1]==identity,
              v[2] == (try Self.wire(card:table.card,step:step,requestedFS:fs)),v[3]==reference
        else {throw Self.invalid}
        let next=try Self.target(phase,current:previous,fs:fs)
        let priorStep=try Self.target(phase,current:phase.zero,fs:100000)
        let changed=next != previous
        let polls=Int(v[7]&0xffffffff)
        let count=84+polls+(changed ? 3:0)
        let writeCount=changed ? 5:0
        guard (step==1 || (table.card=="A" || step==2 ? previous==phase.zero : step==4 || previous==priorStep)),
              v[4]==UInt64(phase.zero)|(UInt64(phase.stepAS)<<32),
              v[5]==UInt64(previous)|(UInt64(next)<<32),
              v[6]==UInt64(count)|(UInt64(writeCount)<<32),v[7]>>32==2,
              changed ? (2...4000).contains(polls) && v[8]>=572000 : polls==0,
              v[8]<1500000,v[9]==0x100000001,v[10...].allSatisfy({$0==0})
        else {throw Self.invalid}
        words=v;self.step=step;self.reference=reference
        registryID=table.registryID;card=table.card;tableSHA256=hash
        requestedFS=fs;prior=previous;code=next;zero=phase.zero;stepAS=phase.stepAS
        reads=count;writes=writeCount;readyPolls=polls;elapsedUS=Int(v[8])
    }

    var fields:[String:Int] {
        // An archived sidecar can be decoded before its wire has been
        // checked. Refuse out-of-range values without trapping on input.
        guard (1...4).contains(step),(-200000...200000).contains(requestedFS),
              reference>0,reference<=JointSeriesPass.mask else {return [:]}
        return ["OscStep":step,"OscAmount":200000+requestedFS,"OscReference":Int(reference),
         "OscZero":zero,"OscStepAS":stepAS,"OscPrior":prior,"OscCode":code,
         "OscReads":reads,"OscWrites":writes,"OscReadyPolls":readyPolls,"OscChecks":2,
         "OscElapsed":elapsedUS,"OscRestored":1,"OscReady":1,"OscFailure":0,"OscAt":0,"OscLast":0]
    }
}
