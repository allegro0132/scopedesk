import Foundation

extension LiveReferenceTests {
    static func balanceChecks(_ survey:ADCSurvey,_ map:ADCMap)throws {
        let ready=["ToneProtocol":1,"ACBurstProtocol":1,"ADCMapProtocol":1,"PCICommand":0]
        precondition(ADCBalance.supported(ready))
        for field in ready.keys {
            var p=ready;p[field]=nil;precondition(!ADCBalance.supported(p))
            p[field]=9;precondition(!ADCBalance.supported(p))
        }
        let prior=["ToneRound":2,"ToneRestored":1,"ToneOK":1,"LiveRefOrdinal":3,"LiveRefVerifiedThrough":3]
        let after=ready.merging(prior) {_,b in b}
        precondition(ADCBalance.supported(after))
        for field in ["ToneInFlight","LiveRefInFlight","ADCMapInFlight","LiveRefOrdinal","LiveRefVerifiedThrough",
                      "ToneOK","ToneRestored","ToneRound"] {
            var p=after;p[field]=Int(UInt32.max);precondition(!ADCBalance.supported(p))
        }
        var submitted=0
        for when in 1...3 {
            var checks=0
            let interrupted=try ADCBalance.inspect(survey,stopped:{checks+=1;return checks==when}) {_ in
                submitted+=1
                return map
            }
            precondition(interrupted==nil && checks==when && submitted==(when==3 ? 1:0))
        }
        let incomplete=try ADCBalance.inspect(survey,stopped:{false}) {_ in nil}
        precondition(incomplete==nil)
        let n=try ADCBalance.inspect(survey,stopped:{false}) {burst in
            precondition(burst.envelope.round==2)
            submitted+=1
            return map
        }!
        precondition(submitted==2)
        precondition(n.state == .repeatable && n.channels.count==2 && !n.trimsApplied && !n.calibrationVerified)
        for p in n.channels {
            precondition(p.groups.count==4 && abs(p.dmaOddOverEven!-1)<0.0001 && abs(p.dmaOddMinusEvenPS!)<0.05)
        }
        try JSONEncoder().encode(n).write(to:URL(fileURLWithPath:CommandLine.arguments[4]+".fit.json"))
        reject {_=try ADCBalance(ADCSurvey(screen:survey.screen,burst:nil),map)}
        let f=193.81
        func run(_ ratio:Double,_ ps:Double,_ step:Int,_ reverse:Bool,_ fault:Int=0)throws -> ADCBalance.Pair {
            var x=[[Double]](),y=[[Double]]()
            for j in 0..<1024 {
                let origin=fault==1 ? 0:Double(j)*2.399963229728653
                let level=fault==2 ? 8.0:235.0+7*cos(Double(j))
                let change=j>=512
                let speed=f+(change && fault==3 ? 0.4:0)
                let r=ratio+(change && fault==4 ? 0.03:0)
                let delay=Double(step)*400+ps+(change && fault==5 ? 8:0)
                func lane(_ amp:Double,_ dt:Double)->[Double] {
                    var row=[Double]()
                    for i in 0..<24 {
                        let a=origin+2*Double.pi*speed*(Double(i)/1250+dt*1e-6)
                        let v=amp*cos(a)+3*sin(2*a+0.4)+5.1*cos(3*a-0.7)
                        row.append((v+sin(41.7*Double(j)+3.4*Double(i))).rounded())
                    }
                    let dc=row.reduce(0,+)/24
                    return row.map {$0-dc}
                }
                x.append(lane(level,0));y.append(lane(level*r,delay))
            }
            let ref=ADCBalance.Reference(frequencyMHz:f,ratio:ratio,phaseResidualPS:ps,step:step)
            return try ADCBalance.estimate(0,x,y,reference:ref,fifo:[3,0],dma:reverse ? [1,0]:[0,1])
        }
        var maxSkew=0.0,maxGain=0.0
        for direction in [-1,1] {
            for reverse in [true,false] {
                for s in [-1.0,1.0] {
                    let r=1+s*0.014,ps = -s*15.3
                    let fit=try run(r,ps,direction,reverse)
                    precondition(fit.stable)
                    maxSkew=max(maxSkew,abs(fit.dmaOddMinusEvenPS!-(reverse ? -ps:ps)))
                    maxGain=max(maxGain,abs(fit.dmaOddOverEven!-(reverse ? 1/r:r)))
                }
            }
        }
        for fault in 1...5 {
            let result=try run(0.99,15,1,false,fault)
            precondition(!result.stable)
        }
        print("ADC balance: both DMA orders and FIFO directions, 5 negative controls, max skew \(maxSkew) ps, gain \(maxGain)")
        precondition(maxSkew<0.3 && maxGain<0.0004)
    }
}
