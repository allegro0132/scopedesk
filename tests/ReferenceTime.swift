import Foundation
import CryptoKit

@main
struct ReferenceTimeTest {
    struct Case: Decodable {
        let low, high, divisor, checked, clamped, fractional: Int
        let sha256:String
    }
    struct Proof: Decodable {
        let kernel:String
        let synthetic, exhaustive:Bool
        let cases:[Case]
    }

    static func main() throws {
        let proof=try JSONDecoder().decode(Proof.self,from:Data(contentsOf:
            URL(fileURLWithPath:"docs/reference-time-ni.json")))
        precondition(proof.synthetic && proof.exhaustive && proof.kernel=="nihsdrk0001212")
        var keys=Set<Int>(), total=0
        for test in proof.cases {
            precondition((test.low==73 && test.high==171) || (test.low==75 && test.high==178))
            precondition(test.divisor==1 || test.divisor==1250)
            precondition(keys.insert(2000*test.low+test.divisor).inserted)
            let width=test.high-test.low, bounds=test.low...test.high
            let pre=test.divisor==1 ? 1280000:1024, post=test.divisor==1 ? 1359936:1024
            var evidence=Data(), clamped=0, fractional=0
            var prior=Array<AnalogTiming?>(repeating:nil,count:4096)
            for i in 0...1 {
                let a:UInt64 = i==0 ? 100000:600001
                let b=a+(i==0 ? 300001:612504)
                for k in 0..<4096 {
                    let fine=((b+3)<<12)|UInt64(k)
                    let t=AnalogTiming(start:a,reference:b,fine:fine,bounds:bounds,divisor:test.divisor)!
                    precondition(t.rawCode==(k&255) && t.phase==k/256 && bounds.contains(t.clampedCode))
                    precondition(t.groupFraction>=0 && t.groupFraction<1)
                    let begin=t.referenceGroup-pre
                    let unit=t.groupDenominator
                    let origin=Int(a)*16*width+begin*unit
                    let num=origin+pre*unit+t.groupNumerator
                    precondition(t.nominalOffsetPS>=0 && t.nominalOffsetPS<800*Double(t.divisor))
                    if test.divisor==1 {
                        let sample=t.pairEstimate!
                        let elapsed=(Int(b-a)*16+t.phase)*width-(t.clampedCode-test.low)
                        precondition(sample.sampleFromStart==elapsed/width && sample.withinGroup==(elapsed/width)%2)
                        precondition(sample.numerator==elapsed%width && sample.denominator==width)
                        precondition(sample.nominalResidualPS>=0 && sample.nominalResidualPS<400)
                        precondition(abs(t.nominalOffsetPS-Double(sample.withinGroup)*400-sample.nominalResidualPS)<1e-9)
                        precondition(!sample.orderVerified && sample.sampleInRecord(pretriggerGroups:pre)==pre*2+sample.withinGroup)
                        precondition(sample.sampleInRecord(pretriggerGroups: -1)==nil &&
                                     sample.sampleInRecord(pretriggerGroups:Int.max)==nil)
                    } else {precondition(t.pairEstimate==nil)}
                    if t.rawCode != t.clampedCode { clamped+=1 }
                    if t.groupNumerator>0 { fractional+=1 }
                    // Match the unmodified six k1212 results in the same
                    // order as trace_reference_time.py. No dependency on NI.
                    let fields=[UInt64(i) | (UInt64(k/256)<<32),1,UInt64(begin+pre+post),
                                UInt64(num),UInt64(begin),UInt64(origin),UInt64(t.rawCode)]
                    fields.withUnsafeBytes { evidence.append(contentsOf:$0) }
                    if i==0 {
                        prior[k]=t
                    } else {
                        let old=prior[4095-k]!
                        let d=t.interval(since:old)!
                        let delta=(Int(t.referenceTicks-old.referenceTicks)*16+t.phase-old.phase)*width
                            + old.clampedCode-t.clampedCode
                        precondition(Int(d.wholeTicks)*d.denominator+d.numerator==delta)
                        precondition(d.denominator==16*width && (0..<d.denominator).contains(d.numerator))
                        precondition(old.interval(since:t)==nil)
                    }
                }
            }
            let hash=SHA256.hash(data:evidence).map { String(format:"%02x",$0) }.joined()
            precondition(hash==test.sha256 && test.checked==8192)
            precondition(test.clamped==clamped && test.fractional==fractional)
            total+=test.checked
        }
        precondition(total==32768 && keys.count==4)
        func point(_ reference:UInt64,_ phase:Int,_ code:Int,_ bounds:ClosedRange<Int> = 73...171,
                   start:UInt64=1,divisor:Int=1,shift:Int=0)->AnalogTiming? {
            let raw=(UInt64(Int(reference)+shift)<<12)|UInt64(phase*256+code)
            return AnalogTiming(start:start,reference:reference,fine:raw,bounds:bounds,divisor:divisor)
        }
        let big=(UInt64(1)<<49)-2
        let old=point(big,15,0)!, current=point(big+1,0,170)!
        let fine=current.interval(since:old)!
        precondition(fine.wholeTicks==0 && fine.numerator==1 && fine.denominator==1568)
        precondition(point(big+1,0,171)!.interval(since:old)==nil)
        precondition(point(100,0,74,shift:-19)==point(100,0,74,shift:127))
        precondition(point(100,0,74,shift:-20)==nil && point(100,0,74,shift:128)==nil)
        precondition(point(100,0,74,73...73)==nil && point(100,0,74,0...256)==nil)
        precondition(point(100,0,74,start:100)==nil && point(100,0,74,divisor:0)==nil)
        precondition(point(100,0,74,0...255)!.interval(since:point(99,0,74)!)==nil)
        precondition(point(100,0,74,divisor:1250)!.interval(since:point(99,0,74)!)==nil)
        print("Analog reference",total,"NI tuples, 16384 intervals and boundary cases passed")
    }
}
