import Foundation
@main enum AnalogCaptureTest {
    static func words(_ data:Data) -> [UInt64] {
        data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
            (0..<(raw.count/8)).map { raw.loadUnaligned(fromByteOffset:$0*8,as:UInt64.self) }
        }
    }

    static func main() throws {
        let url=URL(fileURLWithPath:CommandLine.arguments[1],isDirectory:true)
        let original=try Data(contentsOf:url.appendingPathComponent("analog.fixture"))
        let changed=try Data(contentsOf:url.appendingPathComponent("compensated.fixture"))
        let raw=try Data(contentsOf:url.appendingPathComponent("edge.bin"))
        let adjusted=try Data(contentsOf:url.appendingPathComponent("actualtrim.fixture"))
        let values=words(raw)
        var cursor=0
        func take(_ count:Int)->[UInt64] {
            let i=cursor
            cursor+=count
            return Array(values[i..<cursor])
        }
        var edge=[Int16](repeating:-100,count:1024)+[Int16](repeating:100,count:1024)
        precondition(AnalogCapture.halfStep([])==nil && AnalogCapture.halfStep(edge)==0)
        edge[1024] = -40
        precondition(AnalogCapture.halfStep(edge)==1)
        edge[950..<959] = ArraySlice(repeating:100,count:9)
        precondition(AnalogCapture.halfStep(edge)==nil)
        var rejected=0
        for (board,name) in ["A","B"].enumerated() {
            let front=board==0 ? original:changed
            let data=Data((board==0 ? front:adjusted).suffix(CalibrationReport.bytes))
            let entry=UInt64(456+board)
            var meta:[UInt64] = [UInt64(PXIeStampAPI),entry,0,16384,UInt64(data.count),8,50000,7,63,23,0,0,0,0,0,0]
            for (i,range) in [(3,CalibrationReport.external),(5,CalibrationReport.internalTable)] {
                meta[i+10] = UInt64(data[range].reduce(UInt16(0),{ $0 &+ UInt16($1) }))*65537
            }
            let cal = try CalibrationReport(card:name,entry:entry,meta:meta) { n,bytes in
                let start=(n-PXIeCalibrationFirst)*bytes
                return words(data[start..<(start+bytes)])
            }
            guard let p=TomicProfile(cal,card:name,registryID:cal.registryID) else { fatalError() }
            var header=words(front.prefix(128))
            header[1]=entry
            let a=try AnalogReport(test:.front,profile:p,meta:header,words:words(front[128..<(128+PXIeAnalogBytes)]))
            let e=try AnalogReport(test:.edge,profile:p,meta:take(16),words:take(PXIeEdgeTraceWords))
            precondition(a.verified(against:p) && e.verified(against:p))
            let t=take(48)
            var waves=[AnalogCapture.Packet]()
            for _ in 0..<2 {
                let link=take(16),details=take(16)
                let payload=take(PXIeWaveBytes/8).withUnsafeBytes { Data($0) }
                waves.append(.init(link:link,details:details,payload:payload,sha256:CalibrationReport.digest(payload)))
            }
            var m=words(adjusted.prefix(128))
            m[1]=entry
            let trim=try TomicTrimReport(profile:p,meta:m)
            precondition(trim.verified(against:p)==(board==1))
            func make(_ events:[UInt64],_ w:[AnalogCapture.Packet]) -> AnalogCapture {
                AnalogCapture(format:"SD200E01",source:"fixture",table:cal,front:a,edge:e,events:events,waves:w,trim:board==1 ? trim:nil)
            }
            let actual=make(t,waves)
            let second=CommandLine.arguments.count>=3 ? Int(CommandLine.arguments[2])! : 10000
            let span=board==0 ? 1000 : second
            let key=CommandLine.arguments.count==5 ? Int(CommandLine.arguments[3+board])!:FullTriggerChoice.standard(name).key
            let choice=FullTriggerChoice(key:key)!
            let input=choice.input
            precondition(actual.trigger==choice && e.shortChoice==choice && e.published["EdgeChoice"]==key)
            precondition(a.rangeMV==span && a.rangeMV==e.rangeMV)
            precondition(p.forTest(a.rangeMV)?.excursionV==Double(span)/8000)
            precondition(p.forTest(5001)==nil && p.forTest(nil)==nil)
            precondition(a.compensationCodes==(board==0 ? [0,0] : [0x2222,0x2223]) && e.compensationCodes==a.compensationCodes)
            let json=try JSONEncoder().encode(actual)
            let copy=try JSONDecoder().decode(AnalogCapture.self,from:json)
            let decoded=try copy.verified()
            precondition(decoded.map { $0.first } == [30975,31618])
            precondition(p.tdc == 80...180 && decoded.map { $0.seek } == [247680,252928])
            for item in decoded {
                precondition(item.halfStepGroups == [0,0])
                // Both endpoints are rounded independently by the offset DAC.
                // At 5 V and 5190 codes/V, 3243.75 becomes 3244 per side.
                let ticks=Double(span)/1000 * Double(board==0 ? 48000-80*input:5200-10*input)
                // At 2 V both endpoints land on half counts. Round the
                // two positive codes separately to retain the odd span.
                let midpoint=(board==0 ? 32733.0 : 32693.0)+45*Double(input)
                let diff=(midpoint+ticks/8).rounded() - (midpoint-ticks/8).rounded()
                let expected=(choice.rising ? 1.0 : -1.0) * diff * 1024 / ticks
                precondition(abs(item.expectedStep-expected)<1e-8)
                let step=item.steps[input]
                precondition(abs(step-(choice.rising ? 250 : -250))<0.1 && abs(item.steps[1-input])<0.1)
            }
            func reject(_ c:AnalogCapture) {
                do { _=try c.verified(); fatalError("invalid record accepted") } catch { rejected+=1 }
            }
            var tampered=actual
            m[9]^=1<<36
            tampered.trim=try TomicTrimReport(profile:p,meta:m)
            reject(tampered)
            for lead in [1,18,19,20,128] {
                var earlier=t
                let ref=t[33]&((1<<61)-1)
                earlier[35]=(UInt64(5)<<61)|((ref-UInt64(lead))<<12)|(t[35]&4095)
                let shifted=make(earlier,waves)
                if lead==19 { precondition((try? shifted.verified().first?.first)==30975) }
                else { reject(shifted) }
            }
            var boundary=t
            boundary[35]=(t[35] & ~255) | 80
            reject(make(boundary,waves)) // moves the first 128-byte burst
            boundary[35]+=1
            precondition((try? make(boundary,waves).verified().first?.first)==30975)
            reject(make(t,[]));reject(make(t,waves.reversed()))
            reject(make([],waves));reject(make(Array(t.dropLast()),waves))
            for i in (32...47) {
                var bad=t
                bad[i] = .max
                reject(make(bad,waves))
            }
            for i in 0..<2 {
                let w=waves[i]
                for j in [0,10,72,8000,16639] {
                    var changed=w.payload
                    changed[j] ^= 1
                    var bad=waves
                    bad[i] = .init(link:w.link,details:w.details,payload:changed,sha256:w.sha256)
                    reject(make(t,bad))
                }
                var details=w.details
                details[0] ^= (1 << 41)
                var bad=waves
                bad[i] = .init(link:w.link,details:details,payload:w.payload,sha256:w.sha256)
                reject(make(t,bad))
                let opposite=Data(w.payload.reversed())
                bad[i] = .init(link:w.link,details:w.details,payload:opposite,sha256:CalibrationReport.digest(opposite))
                reject(make(t,bad))
            }
            try json.write(to:url.appendingPathComponent("test-"+name+".pxedge"))
        }
        precondition(cursor==values.count)
        print("Analog capture: 4 two-input DMA windows, \(rejected) corrupt reports rejected")
    }
}
