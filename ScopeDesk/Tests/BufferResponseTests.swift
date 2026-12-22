import Foundation

/// Independent synthetic tones. Neither arm the card nor touch a user record.
enum BufferResponseTests {
    typealias Analysis=DeskBufferTones
    typealias Fit=Analysis.Fit

    static func codes(_ hz:Double,_ peak:Double,_ phase:Double=0,offset:Double=0,
                      count:Int=16384) -> [Double] {
        let step=2*Double.pi*hz/2.5e9
        return (0..<count).map { (offset+peak*sin(Double($0)*step+phase)).rounded() }
    }

    static func analysis() throws {
        var maximumFrequencyError=0.0,maximumAmplitudeError=0.0
        for hz in [2.01e6,10e6,10.002739e6,124.091e6,298.993e6,300e6,473.21252e6,499.997e6,500e6] {
            for i in 0..<8 {
                let sign=i%2==0 ? -1.0:1
                let phase=Double(i)*0.6137
                let amplitude=81.37+Double(i)*32
                let n=[16_384,16_291,32_767,32_768][i%4]
                let values=codes(hz,amplitude,phase,offset:sign*112.5,count:n)
                let fit=try Fit.analyze(values)
                precondition(fit.samples==n && fit.issue==nil && fit.residual<0.02)
                maximumFrequencyError=max(maximumFrequencyError,abs(fit.frequency-hz)*Double(n)/2.5e9)
                maximumAmplitudeError=max(maximumAmplitudeError,abs(fit.peak-amplitude))
            }
        }
        precondition(maximumAmplitudeError<0.85 && maximumFrequencyError<0.01)
        print("72 off-bin / phase trials, worst amplitude error",maximumAmplitudeError,
              "ADC codes, frequency error",maximumFrequencyError,"cycles per page")
        let ref=try Fit.analyze(codes(10e6,300))
        let reduced=try Fit.analyze(codes(500e6,300*sqrt(0.5),0.283))
        let off=try Fit.analyze(codes(10.2e6,300))
        let weak=try Fit.analyze(codes(10e6,0.5))
        var rail=codes(10e6,300)
        rail[0] = -512
        let first=try Fit.analyze(rail)
        rail[0]=0
        rail[rail.count-1]=511
        let last=try Fit.analyze(rail)
        precondition(first.issue == .rail && last.issue == .rail)
        let slow=try Fit.analyze(codes(0.1e6,100))
        let dc=try Fit.analyze(Array(repeating:9,count:8192))
        let alias=try Fit.analyze(codes(1.25e9,303,1))
        let two=try Fit.analyze(zip(codes(35e6,195),codes(47e6,221)).map(+))
        let step=try Fit.analyze((0..<1024).map {$0<512 ? -132:160})
        precondition(weak.issue == .weak && dc.issue == .weak && two.issue == .distortion)
        precondition(slow.issue == .unresolved && alias.issue == .unresolved && step.issue != nil)
        let stable=try Analysis.Segment([ref,ref])
        let changed=try Fit.analyze(codes(10e6,240))
        let drift=try Analysis.Segment([ref,ref,off])
        let swing=try Analysis.Segment([changed,ref,ref])
        precondition(drift.issue == .frequencyDrift && drift.problemPage==3)
        precondition(swing.issue == .amplitudeDrift && swing.problemPage==1)
        let signal=try Analysis.Segment([reduced,reduced])
        let clean=Analysis.Channel(index:0,impedance:50,bandMHz:500,mVPerCode:0.97,reference:stable,comparison:signal)
        precondition(abs(clean.changeDB!+3.0103)<0.04)
        for failed in [drift,swing,try Analysis.Segment([ref,weak,last]),try Analysis.Segment([two,ref])] {
            let bad=Analysis.Channel(index:0,impedance:50,bandMHz:500,mVPerCode:1,reference:failed,comparison:signal)
            precondition(bad.changeDB==nil && failed.problemPage != nil)
        }
        for bad in [[],[1.0],Array(repeating:1.0,count:240001),Array(repeating:512.0,count:300),
                    Array(repeating:Double.nan,count:512),Array(repeating:Double.infinity,count:512)] {
            do {_=try Fit.analyze(bad);preconditionFailure("invalid bounds accepted")} catch {}
        }
        print("Tone ratio",clean.changeDB!,"dB, rejected clipping, weak/flat, drift, Nyquist, slow and mixed tones")
    }

    static func compare(_ file:ManualFile,mask:Int) throws {
        let source=SD200Recording.manual(file,0)
        for bad in [(-1,0),(1,1),(0,2)] {
            do {_=try Analysis.measure(source,reference:bad.0,comparison:bad.1);preconditionFailure("invalid selection")}
            catch {}
        }
        var current=0
        let result=try Analysis.measure(source,reference:0,comparison:1) {done,total in
            precondition(total==44 && done==current+1)
            current=done
        }
        precondition(current==44 && result.reference==0 && result.comparison==1 && result.channels.count==2)
        for ch in result.channels {
            let loaded=mask&(1<<ch.index) != 0
            precondition(ch.impedance==(loaded ? 50:1_000_000) && ch.bandMHz==(loaded ? 500:300))
            precondition(ch.mVPerCode==abs(file.levels!.scales[ch.index].mvPerCode))
            let peak=Double(ch.index==0 ? 311:193)
            for (tone,hz) in [(ch.reference,1e7),(ch.comparison,Double(ch.bandMHz)*1e6)] {
                precondition(tone.pages==22 && tone.samples==5_279_872 && tone.issue==nil)
                precondition(abs(tone.peak-peak)<0.75 && abs(tone.frequency-hz)<110)
                precondition(tone.worstResidual<0.02)
            }
            precondition(abs(ch.changeDB!)<0.04)
            print("Tone comparison",mask,ch.index,ch.reference.frequency,ch.comparison.frequency,ch.changeDB!)
        }
    }

    // This removes a byte only from the generated, throwaway fixture.
    // The in-memory sample columns cannot hide an in-flight file edit.
    static func replacedDuringRead(_ file:ManualFile,privateDirectory:URL) throws {
        guard file.url.pathExtension=="fixture",
              file.url.deletingLastPathComponent().standardizedFileURL==privateDirectory.standardizedFileURL,
              privateDirectory.lastPathComponent.hasPrefix("BufferTone-") else {throw ManualReport.invalid}
        let handle=try FileHandle(forWritingTo:file.url)
        defer {try? handle.close()}
        let count=try handle.seekToEnd()
        var changed=false
        do {
            _=try Analysis.measure(.manual(file,0),reference:0,comparison:1) { done,_ in
                if done==1 {
                    do {try handle.truncate(atOffset:count-1);changed=true}
                    catch {preconditionFailure("failed to alter fixture")}
                }
            }
            preconditionFailure("accepted changed file")
        } catch {precondition(changed)}
        print("Rejected in-flight truncation of the synthetic Buffer fixture")
    }

    static func history(_ files:[String]) throws {
        precondition(!files.isEmpty)
        var completed=0
        for name in files {
            try autoreleasepool {
                let input=URL(fileURLWithPath:name)
                let item=try SD200Recording.open(input)
                guard Analysis.supports(item) else {throw SD200Recording.invalid}
                let report=try Analysis.measure(item,reference:0,comparison:item.sections.count-1)
                for ch in report.channels {
                    precondition(ch.reference.samples==5_279_872 && ch.comparison.samples==5_279_872)
                    print(input.pathExtension,report.card,ch.index,
                          ch.reference.issue?.rawValue ?? "clean",ch.comparison.issue?.rawValue ?? "clean")
                    precondition(ch.changeDB==nil)
                }
                completed+=1
            }
        }
        print("Disconnected Buffer history, first and last segments checked",completed)
    }
}
