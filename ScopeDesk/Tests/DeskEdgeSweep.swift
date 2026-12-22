import Foundation

/// Optional offline test using the numeric rows of two previously verified
/// archives. Emulate only page delivery at the current API. This executable
/// has neither IOKit nor the ScopeDesk application in its source list.
@main enum DeskEdgeSweep {
    static let error = ScopeError("Invalid calibration archive or inconsistent trigger plan")

    static func fixture(_ url:URL,card:String) throws -> TomicProfile {
        let table = try DeskTableFixture.emulate(url,card:card,entry:card=="A" ? 456:457)
        guard let p = TomicProfile(table,card:card,registryID:table.registryID) else { throw error }
        print("Verified",card,"archive in offline receiver v"+String(p.version))
        return p
    }

    static func sweep(_ base:TomicProfile) throws {
        var accepted=0, rejected=0, adjacent=0, modes=0
        for mv in TomicProfile.testRanges {
            for band in TomicFrontPreset.bands {
                guard let profile = base.forTest(mv,bandMHz:band) else { throw error }
                let budget = try SenseReport.budget(profile)
                for i in 0...1 {
                    for rising in [false,true] {
                        for width in InputHysteresis.allCases {
                            modes += 1
                            var pick=DeskEdgePick(input:i,rising:rising,hysteresis:width)
                            var last:Int?
                            var codes=[Int?]()
                            for n in -500...500 {
                                pick.setSteps(n)
                                let graph=DeskEdgeEstimate(pick,profile:profile)
                                // Independently follow the signed receiver's request
                                // and compare its key and both comparator outputs.
                                guard let c=SenseChoice.recordRequest(rangeMV:mv,input:i,rising:rising,steps:n,
                                                                      hysteresis:width,version:profile.version),
                                      let plan=profile.sensePlan(key:c.key,receiver:true),
                                      Int(plan.offsetDAC)==budget.centers[i] else {
                                    guard graph == nil else { throw error }
                                    codes.append(nil)
                                    last=nil; rejected += 1; continue
                                }
                                guard let g=graph, g.choice==c, c.levelUV==n*(mv/2),
                                      g.triggerDAC==Int(rising ? plan.highDAC:plan.lowDAC),
                                      g.rearmDAC==Int(rising ? plan.lowDAC:plan.highDAC),
                                      g.triggerMV==1000*(rising ? plan.highV:plan.lowV),
                                      g.rearmMV==1000*(rising ? plan.lowV:plan.highV) else { throw error }
                                if last == g.triggerDAC { adjacent += 1 }
                                codes.append(g.triggerDAC)
                                last=g.triggerDAC
                                accepted += 1
                            }
                            for dir in [-1,1] {
                                for k in codes.indices {
                                    var next:Int?
                                    if let code=codes[k] {
                                        var j=k+dir
                                        while codes.indices.contains(j), let other=codes[j] {
                                            if code != other { next=j-500; break }
                                            j+=dir
                                        }
                                    }
                                    pick.setSteps(k-500)
                                    guard pick.nextLevel(dir,profile:profile) == next else { throw error }
                                }
                            }
                        }
                    }
                }
            }
        }
        guard accepted+rejected==modes*1001, accepted>0 else { throw error }
        print(base.card,modes,"modes",accepted,"valid",rejected,"rejected",adjacent,"adjacent equal trigger DACs, both nudge directions verified")
    }

    static func splitPaths(_ base:TomicProfile) throws {
        var paths=0, requests=0, accepted=0, blocked=0
        for (j,mv) in TomicProfile.testRanges.enumerated() {
            for (k,band) in TomicFrontPreset.bands.enumerated() {
                let otherMV=TomicProfile.testRanges[(j+3)%TomicProfile.testRanges.count]
                let otherBand=TomicFrontPreset.bands[(k+1)%TomicFrontPreset.bands.count]
                guard let second=TomicFrontPreset(rangeMV:otherMV,bandMHz:otherBand),
                      let split=TomicFrontPreset(rangeMV:mv,bandMHz:band,second:second),
                      let p=base.qualified(split) else { throw error }
                for i in 0...1 {
                    for offset in -4...4 {
                        for mask in 0...3 {
                            for load in 0...3 {
                                let held=TomicPosition(offset,-offset,acMask:mask,loadMask:load)!
                                var draft=DeskEdgePick(input:i,rising:true)
                                draft.ac0=mask&1 != 0; draft.ac1=mask&2 != 0
                                draft.load0=load&1 != 0; draft.load1=load&2 != 0
                                draft.offset0=offset; draft.offset1 = -offset
                                let allowed=(0...1).allSatisfy { n in
                                    held.impedanceOhms[n] != 50 || p.range(n)<5000 || (p.range(n)==5000 && offset==0)
                                }
                                guard draft.path(p,receiver:true) == (allowed ? held:nil) else { throw error }
                                paths+=1
                                if !allowed {
                                    guard DeskEdgeEstimate(draft,profile:p)==nil else { throw error }
                                    blocked+=1
                                    continue
                                }
                                let span=i==0 ? mv:otherMV
                                let axis=DeskTriggerAxis(i==0 ? offset:-offset)!
                                let budget=try? SenseReport.budget(p,position:held)
                                for rise in [true,false] {
                                    draft.rising=rise
                                    draft.hysteresis=rise ? .wide:.automatic
                                    for n in [axis.limits.lowerBound,-11,0,11,axis.limits.upperBound] {
                                        requests+=1
                                        draft.setSteps(n)
                                        let graph=DeskEdgeEstimate(draft,profile:p)
                                        guard let c=SenseChoice.recordRequest(rangeMV:span,input:i,rising:rise,
                                                    steps:n,settings:held,hysteresis:draft.hysteresis,
                                                    preset:split,version:p.version),
                                              let plan=p.sensePlan(key:c.key,receiver:true),
                                              let budget, Int(plan.offsetDAC)==budget.centers[i] else {
                                            guard graph==nil else { throw error }
                                            continue
                                        }
                                        guard let g=graph,g.choice==c,g.choice.held==held,c.levelUV==n*(span/2),
                                              g.triggerDAC==Int(rise ? plan.highDAC:plan.lowDAC),
                                              g.rearmDAC==Int(rise ? plan.lowDAC:plan.highDAC) else { throw error }
                                        accepted+=1
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        guard accepted>0,blocked>0 else { throw error }
        print(base.card,"split",paths,"paths",blocked,"blocked terminations",requests,"requests",accepted,"valid")
    }

    static func main() throws {
        guard CommandLine.arguments.count==3 else { throw error }
        for (i,card) in ["A","B"].enumerated() {
            let base=try fixture(URL(fileURLWithPath:CommandLine.arguments[1+i]),card:card)
            try sweep(base)
            try splitPaths(base)
        }
    }
}
