import Foundation

/// Per-binding, internal DC transfer. A high-Z floating input is not a
/// traceable voltage standard. Apply differential offsets and relative gain
/// only. Report common-mode error without changing the factory scale.
struct LiveRefDC:Codable,Equatable,Sendable {
    struct Rejected:Error,LocalizedError {
        let measurement:Int
        var errorDescription:String? {
            L("Internal ADC check failed at step {0}. No new settings were applied.",measurement)
        }
    }
    static let train=[1,5,3, 5,3,1, 3,1,5]
    static let verify=[3,1,4,2,5, 5,2,3,4,1, 4,1,5,3,2]
    static let sequence=train+verify
    static var count:Int {sequence.count*2}

    // Alternate channels, trigger polarities and the order of the levels.
    // Never use the comparator's moving waveform to calibrate its own gain.
    static func request(_ id:FleetBinding,_ index:Int,bandMHz:UInt32?=nil)->LiveRefSettings? {
        guard LiveRefIO.calibrationBand(bandMHz),(0..<count).contains(index) else {return nil}
        let input=1-index%2,rising=(index/2).isMultiple(of:2)
        let slot=UInt32(sequence[index/2])
        return LiveRefSettings(id:id,input:input,rising:rising,steps:rising ? -16:16,
                points:65536,diagnostic:true,batch:true,quarter:2,io:LiveRefIO(dcSlot:slot,bandMHz:bandMHz))
    }

    struct Reading:Codable,Equatable,Sendable {
        let ordinal,input,slot:Int
        let rising:Bool
        let reference:UInt64
        let modelMV,evenMV,oddMV,noiseMV,driftMV:Double
        var bandMHz:UInt32?=nil
        var difference:Double {oddMV-evenMV}
        func valid(_ at:Int)->Bool {
            guard (0..<LiveRefDC.count).contains(at),ordinal>0,ordinal<=Int(UInt32.max),
                  input==at%2,slot==LiveRefDC.sequence[at/2],rising==(at/2).isMultiple(of:2),
                  reference>0,reference<1<<61,
                  abs(modelMV-Double(slot-3)*62.5)<2,
                  abs(evenMV-modelMV)<20,abs(oddMV-modelMV)<20,
                  abs(difference)<12,(0.08...6).contains(noiseMV),(0...8).contains(driftMV)
            else {return false}
            return true
        }

        static func measure(_ frame:LiveRefFrame,_ index:Int,modelMV:Double)throws->Reading {
            let bad=Rejected(measurement:index+1)
            guard frame.hit,frame.settings==LiveRefDC.request(frame.settings.id,index,bandMHz:frame.settings.io.bandMHz),
                  let slot=frame.settings.io.dcSlot,frame.points==65536,frame.scales.count==2,
                  frame.cycle != nil,frame.segment==0,frame.pair==nil else {throw bad}
            let input=1-frame.settings.input
            let values=frame.millivolts(input)
            guard values.count==65536,values.allSatisfy({abs($0)<210}) else {throw bad}
            var means=[Double](),noise=0.0,drift=0.0
            for lane in 0...1 {
                var sum=0.0,power=0.0,blocks=[Double]()
                // Eight disjoint blocks, excluding the vicinity of the
                // other input's trigger and the ends of the short record.
                for first in [1024,4096,7168,10240,19456,22528,25600,28672] {
                    var value=0.0
                    for k in first..<(first+3072) {
                        let y=values[k*2+lane]
                        value+=y;power+=y*y
                    }
                    sum+=value
                    blocks.append(value/3072)
                }
                let average=sum/24576
                means.append(average)
                noise=max(noise,sqrt(max(0,power/24576-average*average)))
                drift=max(drift,blocks.max()!-blocks.min()!)
            }
            let result=Reading(ordinal:frame.ordinal,input:input,slot:Int(slot),rising:frame.settings.rising,
                    reference:frame.reference,modelMV:modelMV,evenMV:means[0],oddMV:means[1],
                    noiseMV:noise,driftMV:drift,bandMHz:frame.settings.io.bandMHz)
            guard result.valid(index) else {throw bad}
            return result
        }
    }

    struct Fit:Codable,Equatable,Sendable {
        let input:Int
        let offsetMV,ratio,evenSlope,oddSlope:Double
        let maximumCommonErrorMV,beforeMV,afterMV:Double
        var apply:Bool {beforeMV-afterMV>0.04 && afterMV<0.85*beforeMV && afterMV<0.65}
        func corrected(_ mv:Double,odd:Bool)->Double {
            let f=sqrt(ratio)
            return odd ? (mv-offsetMV*0.5)/f : (mv+offsetMV*0.5)*f
        }
    }
    struct Checked:Equatable,Sendable,Encodable {
        let id:FleetBinding
        let tableSHA256:String
        let fits:[Fit]
        let firstOrdinal,lastOrdinal:Int
        var bandwidthMHz:Int=20
    }
    let id:FleetBinding
    let tableSHA256,boot:String
    let readings:[Reading]

    func checked(for module:FleetBinding,boot session:String,hash:String,bandMHz expected:UInt32?=nil)throws->Checked {
        let bad=Rejected(measurement:Self.count)
        guard id==module,id.valid,boot==session,!session.isEmpty,tableSHA256==hash,hash.utf8.count==64,
              hash.utf8.allSatisfy({(48...57).contains($0) || (97...102).contains($0)}),
              LiveRefIO.calibrationBand(expected),readings.count==Self.count,
              readings.enumerated().allSatisfy({$0.element.bandMHz==expected && $0.element.valid($0.offset)}),
              zip(readings,readings.dropFirst()).allSatisfy({$1.ordinal==$0.ordinal+1 && $1.reference>$0.reference})
        else {throw bad}
        let fits=try (0...1).map { i in
            let rows=readings.filter {$0.input==i}
            let train=Array(rows.prefix(Self.train.count)),verify=Array(rows.dropFirst(Self.train.count))
            func median(_ a:[Double])->Double {LiveRefAlignment.median(a)}
            func mean(_ a:[Double])->Double {a.reduce(0,+)/Double(a.count)}
            // The same point must reconstruct the same DAC model every time.
            for slot in 1...5 {
                let values=rows.filter {$0.slot==slot}
                guard let v=values.first,values.allSatisfy({abs($0.modelMV-v.modelMV)<1e-8})
                else {throw bad}
            }
            func slope(_ key:KeyPath<Reading,Double>)->Double {
                let neg=train.filter {$0.slot==1},pos=train.filter {$0.slot==5}
                return (median(pos.map{ $0[keyPath:key] })-median(neg.map{ $0[keyPath:key] })) /
                       (pos[0].modelMV-neg[0].modelMV)
            }
            let even=slope(\.evenMV),odd=slope(\.oddMV)
            guard (0.88...1.12).contains(even),(0.88...1.12).contains(odd) else {throw bad}
            // The differential slope is much less sensitive to common
            // pickup on an open connector than two independent DC zeros.
            let neg=train.filter {$0.slot==1},pos=train.filter {$0.slot==5}
            let average=(odd+even)*0.5
            let deltaSlope=(median(pos.map(\.difference))-median(neg.map(\.difference))) /
                (pos[0].modelMV-neg[0].modelMV)
            let ratio=(average+0.5*deltaSlope)/(average-0.5*deltaSlope)
            let delta=median(train.map { $0.difference-deltaSlope*($0.oddMV+$0.evenMV)/(2*average) })
            guard abs(delta)<=6,abs(ratio-1)<=0.06 else {throw bad}
            let f=sqrt(ratio)
            var worst=0.0,raw=[Double](),adjusted=[Double]()
            for slot in 1...5 {
                let rows=verify.filter {$0.slot==slot}
                guard rows.count==3 else {throw bad}
                let residual=rows.map {($0.oddMV-delta*0.5)/f-($0.evenMV+delta*0.5)*f}
                let error=median(rows.map{0.5*($0.oddMV+$0.evenMV)-$0.modelMV})
                worst=max(worst,abs(error))
                guard abs(error)<12,residual.allSatisfy({abs($0)<2.0}) else {throw bad}
                raw.append(median(rows.map(\.difference)))
                adjusted.append(median(residual))
            }
            func rms(_ x:[Double])->Double {sqrt(mean(x.map{$0*$0}))}
            return Fit(input:i,offsetMV:delta,ratio:ratio,evenSlope:even,oddSlope:odd,
                       maximumCommonErrorMV:worst,beforeMV:rms(raw),afterMV:rms(adjusted))
        }
        return Checked(id:id,tableSHA256:hash,fits:fits,firstOrdinal:readings[0].ordinal,
                       lastOrdinal:readings[Self.count-1].ordinal,bandwidthMHz:Int(expected ?? 20))
    }
}
