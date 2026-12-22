import Foundation

@main enum ClockTest {
    static func synthetic() {
        typealias Read=DuoClock.Read
        func series(_ increment:Int,_ delay:Int,_ root:Int=1000)->[Read] {
            (0..<32).map {i in
                let t=root+delay+i*10000
                return Read(before:t-2,after:t+2,bytes:8000+i*increment*8)
            }
        }
        let a=series(10000,0),b=series(10001,704)
        let up=DuoClock.compare(a,b)!
        precondition(up.commonBeginUS==1706 && up.commonEndUS==310998)
        precondition(abs(up.bOverAPPM-100)<1e-6 && abs(up.endpointBOverAPPM-100)<1e-6)
        precondition(abs(up.fittedDifferenceGroups-30.9292)<1e-6)
        precondition(up.lowerDifferenceGroups<=30 && up.upperDifferenceGroups>=31)
        precondition(up.a.observations==30 && up.b.observations==30)
        precondition(up.b.maxResidualGroups<1e-8 && up.a.maxReadUS==4)
        let down=DuoClock.compare(b,a)!
        precondition(abs(down.bOverAPPM+1e6/10001)<1e-6 && down.upperDifferenceGroups == -up.lowerDifferenceGroups)
        let flat=DuoClock.compare(a,series(10000,7999))!
        precondition(flat.bOverAPPM==0 && flat.fittedDifferenceGroups==0)
        let exact=a.map { Read(before:$0.before,after:$0.before,bytes:$0.bytes) }
        let perfect=DuoClock.compare(exact,exact)!
        precondition(perfect.lowerDifferenceGroups==0 && perfect.upperDifferenceGroups==0)
        let few=Array(a.prefix(8))
        precondition(DuoClock.compare(few,few)==nil)
        precondition(DuoClock.compare(a,Array(b.dropLast()))==nil)
        precondition(DuoClock.compare(a,series(10000,500000))==nil)
        for invalid in [Read(before:0,after:2,bytes:a[7].bytes),
                        Read(before:69000,after:68000,bytes:a[7].bytes),
                        Read(before:69000,after:70000,bytes:a[6].bytes),
                        Read(before:69000,after:Int.max,bytes:a[7].bytes),
                        Read(before:69000,after:71000,bytes:Int.max)] {
            var x=a
            x[7]=invalid
            precondition(DuoClock.compare(x,b)==nil)
        }
        var noisy=b
        let side=b[8]
        noisy[8]=Read(before:side.before,after:side.after,bytes:side.bytes+112)
        let perturbed=DuoClock.compare(a,noisy)!
        precondition(perturbed.b.maxResidualGroups>12 && perturbed.endpointBOverAPPM==up.endpointBOverAPPM)
    }

    static func main() throws {
        synthetic()
        for name in CommandLine.arguments.dropFirst() {
            let file=try DuoRecording.open(URL(fileURLWithPath:name))
            let report=try DuoClock(file)
            precondition(!report.phaseVerified && !report.synchronized && !report.timebaseVerified && !report.triggerShared)
            FileHandle.standardOutput.write(try DuoRecording.bytes(report))
            FileHandle.standardOutput.write(Data([10]))
        }
    }
}
