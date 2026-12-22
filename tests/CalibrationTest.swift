import Foundation

@main enum CalibrationTest {
    static func main() throws {
        let buffer=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        var words=[UInt64](repeating:0,count:buffer.count/8)
        _=words.withUnsafeMutableBytes { buffer.copyBytes(to:$0) }
        let header=Array(words.prefix(PXIeCalibrationScalars))
        let service=Array(words.suffix(PXIeCalibrationHistoryScalars))
        let raw=Array(words.dropFirst(header.count).dropLast(service.count))
        precondition(raw.count*8==CalibrationReport.bytes)
        func read(_ meta:[UInt64], _ image:[UInt64]=raw, _ truncated:Int=0) throws -> CalibrationReport {
            var next=0
            return try CalibrationReport(card:"A",entry:456,meta:meta) { n,bytes in
                precondition(meta[2]==0 && n==PXIeCalibrationFirst+next && bytes==3584)
                let i=next*(bytes/8)
                next+=1
                return Array(image[i..<(i+bytes/8-truncated)])
            }
        }
        var firstPage=header
        firstPage[3]=0x500
        firstPage[5]=8
        let firstReport=try read(firstPage)
        precondition(firstReport.verified && firstReport.published["CalBase"]==0x500)
        for (i,value) in [(3,0),(3,0x4fc),(3,0x501),(3,0x504),(3,0xffc),(3,0x9004),(5,7),(5,9),(6,0)] {
            var bad=firstPage
            bad[i]=UInt64(value)
            precondition((try? read(bad))==nil)
        }
        let report=try read(header)
        precondition(report.verified && report.published["CalReady"]==1 && report.registryID=="0x1c8")
        let data=try JSONEncoder().encode(report)
        let copy=try JSONDecoder().decode(CalibrationReport.self,from:data)
        precondition(copy.verified && copy.sha256==report.sha256)
        for i in 0..<16 where i != 6 {
            var bad=header
            bad[i] ^= 1
            if i==9 {bad[i] = 32}
            precondition((try? read(bad))==nil)
        }
        var failed=header
        failed[2]=12
        failed[7]=3
        failed[8]=31
        let error=try read(failed)
        precondition(error.failure=="checksum" && !error.verified && error.numeric==nil && error.sha256==nil)
        for position in [0,4,123,387,388,7815,7816,8039,8040,8120,8123,8124,8127,28671] {
            var damage=raw
            damage[position/8] ^= UInt64(1)<<((position%8)*8)
            precondition((try? read(header,damage))==nil)
        }
        precondition((try? read(header,raw,1))==nil)
        var object=try JSONSerialization.jsonObject(with:data) as! [String:Any]
        object["sha256"]=String(repeating:"0",count:64)
        let wrong=try JSONDecoder().decode(CalibrationReport.self,from:JSONSerialization.data(withJSONObject:object))
        precondition(!wrong.verified)
        let history = try CalibrationHistory(report,words:service)
        let ext = history.externalCalibration, own = history.selfCalibration
        precondition(history.matches(report) && history.matches(copy) && !history.matches(firstReport))
        precondition(ext.count == 116 && ext.storedTemperatureC == 26.875 &&
                     ext.storedTime?.stamp == "2025-06-30 14:17:48")
        precondition(own.count == 83 && own.storedTemperatureC == 26.75 &&
                     own.storedTime?.stamp == "2024-02-29 09:16:42")
        let encoded=try JSONEncoder().encode(history)
        let parsed=try JSONDecoder().decode(CalibrationHistory.self,from:encoded)
        precondition(parsed == history && parsed.matches(report) && !parsed.matches(error) && !parsed.matches(wrong))
        precondition((try? CalibrationHistory(wrong,words:service)) == nil)
        precondition((try? CalibrationHistory(error,words:service)) == nil)
        let dict=try JSONSerialization.jsonObject(with:encoded) as! [String:Any]
        precondition(Set(dict.keys)==Set(["externalCalibration","selfCalibration","version","tableSHA256",
                                           "registryID","card","receiptSHA256"]))
        let plain=String(decoding:data,as:UTF8.self)
        precondition(!plain.contains("storedTime") && !plain.contains("TemperatureC"))
        var changes=0
        func refuse(_ words:[UInt64]) {
            precondition((try? CalibrationHistory(report,words:words)) == nil)
            changes+=1
        }
        refuse(Array(service.dropLast()))
        refuse(service+[0])
        for i in 0..<12 {
            var w=service
            w[i]^=1
            refuse(w)
        }
        for i in [12,14] {
            for date:UInt64 in [0x07e9021d000000,0x07e8021e000000,0x07e80001000000,0x07e80d01000000,
                                0x07e80100000000,0x07e80101180000,0x07e80101003c00,0x07e8010100003c,
                                0x0107e80101000000,0x07e8041f010000,0x27600101000000,0x0101000000] {
                var w=service
                w[i]=date
                refuse(w)
            }
            let flag:UInt64=1<<48
            for info:UInt64 in [1,0xffff00000000,flag<<1,.max,flag|0x7f800000,flag|0xff800000,
                                flag|0x7fc00001,flag|1,flag|0xc3480001,flag|0x43480001] {
                var w=service
                w[i+1]=info
                refuse(w)
            }
            var w=service
            w[i]=0
            w[i+1]=flag
            refuse(w)
            w[i+1]=0
            let missing=try CalibrationHistory(report,words:w)
            precondition(missing.matches(report) && missing.externalCalibration.empty == (i==12) &&
                         missing.selfCalibration.empty == (i==14))
            w[i+1]=flag|0x100000000|UInt64(Float(-15.125).bitPattern)
            let partial=try CalibrationHistory(report,words:w)
            let part=i==12 ? partial.externalCalibration:partial.selfCalibration
            precondition(part.storedTime==nil && part.count==1 && part.storedTemperatureC == -15.125)
            w[i]=0x07d0021d000000
            w[i+1]=flag|0x80000000
            let zero=try CalibrationHistory(report,words:w)
            let decoded=try JSONDecoder().decode(CalibrationHistory.self,from:JSONEncoder().encode(zero))
            precondition(decoded.matches(report))
        }
        func changed(_ item:[String:Any]) throws {
            let h=try JSONDecoder().decode(CalibrationHistory.self,from:JSONSerialization.data(withJSONObject:item))
            precondition(!h.matches(report))
            changes+=1
        }
        for (key,v) in ["registryID":"0x1c9","card":"B","tableSHA256":"wrong","receiptSHA256":"wrong"] {
            var row=dict
            row[key]=v
            try changed(row)
        }
        for side in ["externalCalibration","selfCalibration"] {
            for key in ["count","storedTemperatureC","storedTime"] {
                var row=dict
                var content=row[side] as! [String:Any]
                if key=="storedTime" {
                    var stamp=content[key] as! [String:Any]
                    stamp["minute"]=18
                    content[key]=stamp
                } else { content[key]=12 }
                row[side]=content
                try changed(row)
            }
        }
        let secondCard=try CalibrationReport(card:"B",entry:456,meta:header) { n,bytes in
            let start=(n-PXIeCalibrationFirst)*(bytes/8)
            return Array(raw[start..<(start+bytes/8)])
        }
        precondition(!history.matches(secondCard))
        print("Calibration history: two calendars, counters, temperatures and \(changes) refusals")
        print("Calibration: C++ to Swift, 8 pages, headers, numeric sums, redaction and replay integrity passed")
    }
}
