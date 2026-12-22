import Foundation

@main enum LaunchTests {
    static func main() throws {
        precondition(CommandLine.arguments.count==3)
        let fixture=try Data(contentsOf:URL(fileURLWithPath:CommandLine.arguments[1]))
        precondition(fixture.count==1536)
        var rejected=0,sessions=0
        var results=[LaunchPair]()
        let base=["ProbeVersion":Int(PXIeStampAPI)-0x51600000+5,"PCICommand":0,
                  "CalReady":1,"CalRestored":1,"CalMatched":63,"Recheck":2,"RecheckRestored":1,
                  "ADCIdentifier":0x41c,"AlignADC":0x8e0]
        precondition(LaunchPair.eligible([base,base]) && LaunchPair.validState([base,base]))
        for j in 0..<2 {
            var reports=[LaunchReport]()
            var rows=[[String:Int]]()
            for i in 0...1 {
                let v=FullAnalogAudit.words(fixture,(2*j+i)*384,48)
                let card=i==0 ? "A":"B",id=UInt64(456+i)
                let report=try LaunchReport.decode(v,card:card,entry:id)
                precondition(report.verified() && report.pulseCount==1-i && report.published.count==27)
                reports.append(report)
                rows.append(base.merging(report.published){_,v in v})
                func reject(_ w:[UInt64]) {
                    precondition((try? LaunchReport.decode(w,card:card,entry:id))==nil,"accepted mutation \(i) \(rejected)")
                    rejected+=1
                }
                precondition(report.published["LaunchAfterSetup"]==(j==0 ? 0x3c076:0x4000))
                for invalid in [0,0x47,0x3c077,0x10108,0x458100,0x7fffffff] {
                    var setup=v
                    setup[46]=invalid==0 ? 0:(UInt64(PXIeLaunchSetupTag)<<32)|UInt64(invalid)
                    reject(setup)
                }
                precondition(report.published["LaunchConfirm"]==report.published["LaunchSelected"])
                for bit in 32...63 {
                    var incorrect=v
                    incorrect[46]^=UInt64(1)<<bit
                    reject(incorrect)
                }
                var previous=v
                let exceptional=i==0 && j==0
                if exceptional {
                    precondition(report.published["LaunchConfirm"]==0x2003)
                    precondition((try? StartProof.inspect(Array(v.prefix(32)),card:card,entry:id))==nil)
                    var wrong=v
                    wrong[46]=(v[46]&0xffff_ffff_0000_0000)|0x4000
                    reject(wrong)
                    wrong=v
                    wrong[25]=v[25]&0xffff_ffff_0000_0000|2
                    reject(wrong)
                } else {
                    var wrong=v
                    wrong[24]=0x200300000002
                    wrong[46]=0x5e0020030003c076
                    if i==0 {wrong[46]=0x5e00200300004000}
                    reject(wrong)
                }
                previous[0]=(previous[0]&0xffff_ffff_0000_0000)|0x516000eb
                previous[32]=previous[0]
                previous[46]=(UInt64(PXIeLaunchSetupTag)<<32)|(v[46]&0xffff_ffff)
                if exceptional {
                    precondition((try? LaunchReport.decode(previous,card:card,entry:id,replay:true))==nil)
                    previous[24]=0x300000002
                }
                let oldSetup=try LaunchReport.decode(previous,card:card,entry:id,replay:true)
                precondition(oldSetup.published.count==26 && oldSetup.published["LaunchConfirm"]==nil)
                previous[0]=(previous[0]&0xffff_ffff_0000_0000)|0x516000e3
                previous[32]=previous[0]
                precondition((try? LaunchReport.decode(previous,card:card,entry:id,replay:true))==nil)
                previous[46]=0
                let replay=try LaunchReport.decode(previous,card:card,entry:id,replay:true)
                precondition(replay.published.count==25 && replay.published["LaunchAfterSetup"]==nil)
                reject(Array(v.dropLast()))
                reject(v+[1])
                for k in v.indices {
                    var bad=v
                    bad[k]=UInt64.max
                    reject(bad)
                }
                for n in [0,1,2,3,4,5,6,7,12,13,19,20,21,22,23,26,27,28,29,30,31,32,33,34,35,36,39,40,41,42,45,47] {
                    var bad=v
                    bad[n]=0
                    reject(bad)
                }
                for (k,value) in [(22,v[21]+1),(20,v[19]+499),(18,v[18]+(1<<32)),(45,v[45]+1),
                                  (32,v[0]+1),(35,v[35]|4096),(13,v[12]+20000),(15,i==0 ? v[5]-1:1),
                                  (29,v[29]^(1<<32)),(38,UInt64(4)|(4<<32)),(1,id+1)] {
                    var bad=v
                    bad[k]=value
                    reject(bad)
                }
                var old=v
                old[0]=v[0]&0xffff_ffff_0000_0000 | 0x516000c5
                old[32]=old[0]
                precondition((try? LaunchReport.decode(old,card:card,entry:id,replay:true))==nil)
                precondition((try? LaunchReport.decode(v,card:i==0 ? "B":"A",entry:id))==nil)
                precondition((try? LaunchReport.decode(v,card:card,entry:id+1))==nil)
            }
            let pair=try LaunchPair.checked(reports)
            precondition(pair.verified() && !pair.phaseVerified && pair.waveformBytes==0)
            precondition(LaunchPair.validState(rows) && !LaunchPair.eligible(rows))
            precondition(!LaunchPair.validState([base,rows[1]]) && !LaunchPair.validState(rows.reversed()))
            for i in 0...1 {
                for key in reports[i].published.keys {
                    var invalid=rows
                    invalid[i].removeValue(forKey:key)
                    precondition(!LaunchPair.validState(invalid))
                    rejected+=1
                }
            }
            for bad in [[],[reports[0]],reports.reversed(),reports+[reports[0]]] as [[LaunchReport]] {
                precondition((try? LaunchPair.checked(bad))==nil)
                rejected+=1
            }
            var same=reports[1].words
            same[1]=456
            same[33]=456
            let other=try LaunchReport.decode(same,card:"B",entry:456)
            precondition((try? LaunchPair.checked([reports[0],other]))==nil)
            var late=reports[1].words
            for k in [2,3,4,5,6,7,12,13,30,31] {late[k]+=10000}
            let delayed=try LaunchReport.decode(late,card:"B",entry:457)
            precondition((try? LaunchPair.checked([reports[0],delayed]))==nil)
            sessions+=try StartTransferTest.exercise(pair.cards.map(\.words),analog:false,matches:pair.matches)
            results.append(pair)
        }
        let coder=JSONEncoder()
        coder.outputFormatting=[.sortedKeys]
        let json=try coder.encode(results)
        let decoded=try JSONDecoder().decode([LaunchPair].self,from:json)
        precondition(decoded==results)
        try json.write(to:URL(fileURLWithPath:CommandLine.arguments[2]),options:.withoutOverwriting)
        print("Paired start: \(results.count) receipts, \(rejected) invalid inputs, \(sessions) coordinator tests")
    }
}
