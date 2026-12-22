import Foundation

/// Exercise the same direct-loader and page reader on complete and early
/// gate recordings. The temporary folder never points at a real session.
extension StreamLevelsTest {
    static func edgeLevels(_ root:URL,seconds:Int) throws {
        let fm=FileManager.default
        let temp=root.appendingPathComponent(UUID().uuidString)
        try fm.createDirectory(at:temp,withIntermediateDirectories:false)
        defer {try? fm.removeItem(at:temp)}
        var scaled=0,raw=0,rejected=0
        var seen=Set<Int>()
        let encoder=JSONEncoder()
        encoder.outputFormatting=[.sortedKeys]
        func reject(_ test:() throws -> Void) {
            do {try test();preconditionFailure("inconsistent comparator plan accepted")} catch {rejected+=1}
        }
        func fixture(_ a:Int,_ b:Int,_ n:Int)->URL {
            root.appendingPathComponent("level-\(a)-\(b)-\(n)")
        }
        for a in 0..<30 {
            let stop=fixture(a,a,0).appendingPathComponent("A-no-start.json")
            let quiet=try StreamStartLevels.read(stop)
            precondition(quiet.expired && quiet.frameSHA256==nil && quiet.seconds==seconds)
            reject { _=try SD200Recording.open(stop) }
            for b in [a,(a+11)%30] {
                let dir=fixture(a,b,a==0 && b==11 ? 1042:3)
                let url=dir.appendingPathComponent("A.pxstream")
                let item=try SD200Recording.open(url)
                guard let f=item.streamFile,let levels=item.streamStart,let gate=f.report.stimulus,
                      gate.passive,!gate.quiet,gate.seconds==seconds,levels.matches(f.report),
                      f.report.origin=="fixture",!quiet.matches(f.report),levels.frameSHA256==f.report.sha256,
                      item.hasScale==(seconds==20) else {throw SD200Plan.changed}
                let direct=try SD200Recording.streamRecording(f,direct:true)
                precondition(direct.streamStart==levels && direct.streamLevels==item.streamLevels)
                let c=levels.comparator
                seen.insert(c.input+(c.rising ? 0:2))
                for page in 1...item.pages {
                    let codes=try item.frame(page:page,nominalClock:true)
                    let tags=codes.metadata.details
                    precondition(tags["startLevelUV"]==String(levels.levelUV))
                    precondition(tags["startSource"]=="analogInputEdge" && tags["voltageVerified"]=="false")
                    precondition(tags["physicalChannelsVerified"]=="false" && tags["timebaseVerified"]=="false")
                    precondition(tags["tableEdgeMV"]==String(c.activeMV) && tags["tableRearmMV"]==String(c.rearmMV))
                    precondition(tags["tableSpacingMV"]==String(levels.spacingMV))
                    precondition(tags["frontPlanSHA256"]==levels.planSHA256)
                    precondition(tags["requestedHysteresisMV"]==c.requestedHysteresisMV.map {String($0)})
                    precondition(codes.unit=="code" && codes.channels.count==4)
                    raw+=4*codes.count
                    if seconds==20 {
                        guard let estimate=item.streamLevels,estimate.start==levels else {throw SD200Plan.changed}
                        let mv=try item.frame(page:page,nominalClock:true,estimateMV:true)
                        precondition(mv.unit==ScopeFrame.estimatedMV && codes.channels==mv.channels)
                        precondition(mv.first==codes.first && mv.count==codes.count && mv.intervalS==codes.intervalS)
                        precondition(mv.metadata.details["tableEdgeMV"]==String(c.activeMV))
                        for (j,ch) in codes.channels.enumerated() {
                            let factor=estimate.scales[j%2],sample=codes.values[ch]!,result=mv.values[ch]!
                            precondition(factor.columns==[j%2,j%2+2] && tags["tableInputL"+String(j)]==String(j%2))
                            precondition(result.count==codes.count && sample.count==codes.count)
                            for k in sample.indices {
                                precondition(abs(result[k]-(sample[k]*factor.mvPerCode+factor.zeroMV))<1e-8)
                            }
                            scaled+=result.count
                        }
                    } else {
                        precondition(!item.hasScale && tags["streamInputLayout"]=="unknown")
                        reject { _=try item.frame(page:page,estimateMV:true) }
                    }
                }
                if a==3 && b==14 {
                    let wave=temp.appendingPathComponent("A.pxstream")
                    let side=temp.appendingPathComponent("A-front.json")
                    try fm.copyItem(at:url,to:wave)
                    let original=try Data(contentsOf:dir.appendingPathComponent("A-front.json"))
                    let plan=try JSONDecoder().decode(StreamFrontPlan.self,from:original)
                    let substituted=StreamFrontPlan(binding:plan.binding+1,table:plan.table,trim:plan.trim,front:plan.front)
                    let other=fixture(a,a,3).appendingPathComponent("A-front.json")
                    let file=try RingFile.open(wave)
                    func deny() throws {
                        let unscaled=try SD200Recording.open(wave)
                        let meta=try unscaled.frame(page:1).metadata.details
                        precondition(!unscaled.hasScale && unscaled.streamStart==nil && meta["tableEdgeMV"]==nil)
                        precondition(meta["startLevelUV"]==String(gate.levelUV))
                        reject { _=try StreamStartLevels.read(wave) }
                        reject { _=try SD200Recording.streamRecording(file,direct:true) }
                        reject { _=try unscaled.frame(page:1,estimateMV:true) }
                    }
                    try deny()
                    for changed in [try encoder.encode(substituted),try Data(contentsOf:other),
                                    original+Data([10]),Data(original.prefix(65))] {
                        try changed.write(to:side)
                        try deny()
                    }
                    try fm.removeItem(at:side)
                    try fm.createSymbolicLink(at:side,withDestinationURL:dir.appendingPathComponent("A-front.json"))
                    try deny()
                    try fm.removeItem(at:side)
                    try original.write(to:side)
                    let restored=try SD200Recording.open(wave)
                    precondition(restored.streamStart==levels)
                    let conflicting=temp.appendingPathComponent("A-no-start.json")
                    try fm.copyItem(at:stop,to:conflicting)
                    reject { _=try StreamStartLevels.read(wave) }
                    reject { _=try StreamStartLevels.read(conflicting) }
                    // Simulate a detached sidecar after open. A retained
                    // recording must keep its own immutable, verified plan.
                    try fm.removeItem(at:side)
                    let page=try restored.frame(page:1,estimateMV:seconds==20)
                    precondition(page.metadata.details["tableEdgeMV"]==String(c.activeMV))
                }
            }
        }
        precondition(seen==[0,1,2,3] && raw==18723840 && scaled==(seconds==20 ? raw:0))
        print("ScopeDesk input start \(seconds) s: \(raw) codes, \(scaled) mV estimates, \(rejected) mismatches rejected")
    }
}
