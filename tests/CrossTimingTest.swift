import Foundation

// Actual v74 control records, synthetic timing words. Never add these
// test-only events to archived hardware results.
@main struct CrossTimingTest {
    struct Capture:Decodable {
        struct Trial:Decodable {
            struct Pair:Decodable {
                struct Card:Decodable {
                    let path,control,trace,times:[UInt64]
                    let card,registryID:String
                    func checked() throws -> ReferenceBurst {
                        try ReferenceBurst(card:card,id:registryID,path:path,control:control,trace:trace,times:times)
                    }
                }
                let a,b:Card
            }
            let pair:Pair
        }
        let trial:Trial
    }
    static func main() throws {
        let file=URL(fileURLWithPath:"docs/v74-session.json")
        let s=try JSONDecoder().decode(Capture.self,from:Data(contentsOf:file)).trial.pair
        let p=try ReferencePair(a:s.a.checked(),b:s.b.checked())
        precondition(p.verified)
        let spacing=(p.a.times[8]-p.a.times[3])*625/4
        func segments(_ epoch:UInt64,_ spacing:UInt64,_ first:UInt64=1500000,_ second:UInt64=1480000,
                      _ stop:UInt64=1340, _ shift:Int=0) -> [TimedSegment] {
            func make(_ n:Int,_ ref:UInt64,_ d:UInt64) -> TimedSegment {
                TimedSegment(record:n+shift,start:String(ref-d),reference:String(ref),sync:String(ref),
                    stopCount:String(stop),referenceMinusStart:String(d),tdc:nil,
                    referenceSpacing:n==2 ? String(spacing) : nil)
            }
            return [make(1,epoch,first),make(2,epoch+spacing,second)]
        }
        let a=segments(12_345_678,spacing)
        let b=segments((1<<60)+7,spacing+1)
        let t=try CrossTiming(p,a:a,b:b)
        precondition(t.verified && t.withinOneGroup && t.intervalDifferenceBMinusA==1 && !t.sampleSkewCalibrated)
        precondition(t.windowsA[0].firstGroup==8576 && t.windowsA[0].seekBytes==68608)
        precondition(t.windowsB[1].firstGroup==8448 && t.windowsB[1].seekBytes==67584)
        var tests=0
        func rejects(_ values:[TimedSegment]){
            tests+=1
            let result=try? CrossTiming(p,a:a,b:values)
            precondition(result?.verified != true)
        }
        rejects([]); rejects([b[0]]); rejects([b[1],b[0]]); rejects([b[0],b[0]])
        rejects(segments(1<<61,spacing)); rejects(segments(50_000_000,spacing,159999))
        rejects(segments(50_000_000,spacing,3000000))
        rejects(segments(50_000_000,spacing,1500000,spacing))
        rejects(segments(50_000_000,spacing,1500000,1480000,0))
        rejects(segments(50_000_000,spacing,1500000,1480000,1331))
        rejects(segments(50_000_000,spacing,1500000,1480000,262145))
        rejects(segments(50_000_000,spacing,1500000,1480000,1340,1))
        for n in -512...512 {
            let delta=UInt64(Int(spacing)+n)
            let result=try CrossTiming(p,a:a,b:segments(999_999_999,delta))
            precondition(result.intervalDifferenceBMinusA==n && result.withinOneGroup==(abs(n)*8<1250))
            tests+=1
        }
        let bad=segments(99_999_999,spacing*2)
        let mismatch=try CrossTiming(p,a:bad,b:bad)
        precondition(mismatch.withinOneGroup && !mismatch.fitsHostObservations && !mismatch.verified)
        print("Cross timing: v74 brackets and synthetic events, \(tests+1) position and interval cases")
    }
}
