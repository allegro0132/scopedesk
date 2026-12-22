import Foundation

/// Virtual PCI and a verified pair of numeric archives. This executable
/// checks requests only and never executes them.
@main
@MainActor
enum DeskAnalogChecks {
    static func main() async throws {
        guard CommandLine.arguments.count==3 else {throw ScopeError("Provide the A and B calibration archives.")}
        let tables=try ["A","B"].enumerated().map { i,name in
            try DeskTableFixture.emulate(URL(fileURLWithPath:CommandLine.arguments[i+1]),card:name,entry:UInt64(12+i))
        }
        try await triggerPreview(tables)
        try await run(tables)
    }

    static func triggerPreview(_ tables:[CalibrationReport]) async throws {
        typealias F=DeskBusFixture
        let warm=F.prepared()
        let devices=[warm[0]]+tables.enumerated().map { i,table in
            F.card(i+2,fields:warm[i+1].probe.merging(table.published){_,v in v})
        }
        let model=DeskModel(streamLibrary:nil)
        model.devices.automatic=true
        var source=F.feed(F.status(devices))
        source.cachedCalibration={card,_ in tables[card=="A" ? 0:1]}
        await model.refreshDevices(using:source)
        guard model.frontRows.count==2,model.sdProfiles.count==2,
              model.tablePreview == .loaded,model.hardware != nil else {throw ScopeError("No pre-check profile")}
        let first=model.devices.edgeA,second=model.devices.edgeB
        let ranges=TomicProfile.testRanges
        var total=0,match=0,declined=0
        for i in 0...1 {
            model.editFront(model.frontRows[i],input:1,.separate(true))
            for channel in 0...1 {
                for (j,span) in ranges.enumerated() {
                    model.editFront(model.frontRows[i],input:1-channel,.range(ranges[(j+1)%ranges.count]))
                    for mhz in TomicFrontPreset.bands {
                        model.editFront(model.frontRows[i],input:channel,.range(span))
                        model.editFront(model.frontRows[i],input:channel,.band(mhz))
                        let row=model.frontRows[i]
                        guard let preview=model.frontTriggerDraft,let qualified=preview.profile,
                              preview.input==channel,preview.span==span,preview.band==mhz,
                              preview.card==row.id,qualified.sha256==tables[i].sha256,qualified.split,
                              qualified.band(channel)==mhz,qualified.range(1-channel)==ranges[(j+1)%ranges.count],
                              DeskDraftTrigger(row,input:channel,table:model.sdProfiles[1-i])==nil
                        else {throw ScopeError("Wrong card, input or profile for trigger preview")}
                        for step in [-500,-499,-317,-1,0,1,235,499,500] {
                            guard let text=preview.level(step) else {throw SD200Plan.changed}
                            precondition(preview.match(text) == .exact(step))
                            precondition(preview.spans(text).contains(span))
                            for rising in [false,true] {
                                total+=1
                                let proposed=preview.estimate(text,rising:rising)
                                var actual=DeskEdgePick(input:channel,rising:rising)
                                actual.setSteps(step)
                                let control=DeskEdgeEstimate(actual,profile:qualified)
                                guard proposed?.choice.key==control?.choice.key,
                                      proposed?.triggerDAC==control?.triggerDAC,
                                      proposed?.rearmMV==control?.rearmMV,
                                      proposed?.highDAC==control?.highDAC,
                                      proposed?.lowDAC==control?.lowDAC else {throw SD200Plan.changed}
                                if let proposed {
                                    precondition(proposed.choice.levelUV==step*span/2 && proposed.choice.input==channel)
                                    match+=1
                                } else {declined+=1}
                            }
                        }
                        precondition(preview.match("0.001") == .nearby(0))
                        precondition(preview.estimate("0.001",rising:true)==nil)
                        precondition(preview.estimate("NaN",rising:false)==nil)
                    }
                }
            }
        }
        precondition(total==2160 && match>0 && match+declined==total)
        precondition(!model.sdDisconnected && !model.armed && model.sdTransfer==nil)
        precondition(model.devices.edgeA==first && model.devices.edgeB==second)
        await model.refreshDevices(using:F.feed(F.status([warm[0],F.card(2),F.card(3)])))
        precondition(model.frontTriggerDraft != nil && model.frontTriggerDraft?.profile==nil)
        print("Threshold preview",total,"requests,",match,"predictions,",declined,"refused, no retained settings")
    }

    static func run(_ tables:[CalibrationReport]) async throws {
        typealias F=DeskBusFixture
        let prepared=F.prepared(front:true)
        let ranges=TomicProfile.testRanges,bands=TomicFrontPreset.bands
        let folder=URL(fileURLWithPath:"/tmp/unused-desk-sweep",isDirectory:true)
        var count=0,valid=0,limits=0,commands=0,loaded=0,termCommands=0
        for split in [false,true] {
            for (j,mv) in ranges.enumerated() {
                for (k,mhz) in bands.enumerated() {
                    let second=TomicFrontPreset(rangeMV:ranges[(j+3)%ranges.count],bandMHz:bands[(k+1)%bands.count])!
                    let preset=TomicFrontPreset(rangeMV:mv,bandMHz:mhz,second:split ? second:nil)!
                    let nodes=[prepared[0]]+tables.enumerated().map { i,report in
                        var values=prepared[i+1].probe.merging(report.published){_,v in v}
                        values["AnalogRangeMV"]=nil
                        values["AnalogBandwidthMHz"]=nil
                        values.merge(preset.fields){_,v in v}
                        return F.card(i+2,fields:values)
                    }
                    let state=F.status(nodes)
                    let target=try SD200Target(state)
                    var source=F.feed(state)
                    source.cachedCalibration={ card,_ in tables[card=="A" ? 0:1] }
                    let model=DeskModel(streamLibrary:nil)
                    model.devices.automatic=true
                    await model.refreshDevices(using:source)
                    model.devices.preferred = .dual
                    let rows=model.analogPaths(target)
                    guard rows.map(\.id)==["A","B"] else {throw ScopeError("Missing paired paths \(preset.field)")}
                    let a=SD200PathDraft(TomicPosition(-2,1,acMask:2)!)
                    let b=SD200PathDraft(TomicPosition(1,-3,acMask:1)!)
                    model.editAnalogPath(a,row:rows[0],target:target)
                    precondition(model.devices.pathA.position == .zero)
                    model.sdDisconnected=true
                    for row in rows {
                        guard row.profile.testPresetField==preset.field else {throw SD200Plan.changed}
                        for offset in -4...4 {
                            for ac in 0...3 {
                                for load in 0...3 {
                                    let requested=TomicPosition(offset,-offset,acMask:ac,loadMask:load)!
                                    var d=SD200PathDraft()
                                    d.first=offset;d.second = -offset
                                    d.term0=load&1 != 0;d.term1=load&2 != 0
                                    d.ac1=ac&2 != 0;d.ac0=ac&1 != 0
                                    d.first=Int.min;d.second=Int.max
                                    precondition(d.position==requested)
                                    var edge=DeskEdgePick(input:1,rising:false)
                                    edge.apply(d)
                                    let allowed=(0...1).allSatisfy { i in
                                        requested.impedanceOhms[i] != 50 || preset.range(i)<5000 ||
                                            (preset.range(i)==5000 && offset==0)
                                    }
                                    precondition(edge.path(row.profile,receiver:true)==(allowed ? requested:nil))
                                    if !allowed {
                                        precondition(!row.allows(d))
                                        limits+=1
                                    } else {
                                        let budget=try? SenseReport.budget(row.profile,position:requested)
                                        let key=requested.ringKey(preset:preset.field,version:row.profile.version)
                                        precondition(row.allows(d)==(budget != nil && key != nil))
                                        if let budget, key != nil {
                                            for i in 0...1 {
                                                let plan=requested.plan(row.profile,input:i)
                                                let band=(requested.impedanceOhms[i]==50 && preset.band(i)==300) ? 500:preset.band(i)
                                                precondition(plan.status==PXIeTomicOK && plan.bandMHz==band &&
                                                             requested.bandwidthMHz(preset.band(i))[i]==band)
                                                precondition(Int(plan.offsetDAC)==budget.centers[i])
                                            }
                                            valid+=1
                                            if load != 0 {loaded+=1}
                                        }
                                    }
                                    count+=1
                                }
                            }
                        }
                    }
                    model.editAnalogPath(a,row:rows[0],target:target)
                    model.editAnalogPath(b,row:rows[1],target:target)
                    precondition(model.devices.pathA==a && model.devices.pathB==b)
                    model.editAnalogPath(b,row:rows[0],target:target)
                    precondition(model.devices.pathA==a)
                    model.focusDevice(2,input:1)
                    let paths=DuoPositions(model.devices.pathA.position,model.devices.pathB.position)
                    let plan=SD200Plan(target:target,action:.duo,duoPaths:paths)
                    let args=try plan.arguments(before:state,folder:folder)
                    precondition(paths.a==a.position && paths.b==b.position)
                    precondition(Array(args.suffix(paths.arguments.count))==paths.arguments)
                    commands+=1
                    model.devices.pair.seconds=20
                    precondition(model.devices.pathA.position == .zero && model.devices.pathB.position == .zero)
                    model.editAnalogPath(a,row:rows[0],target:target)
                    precondition(model.devices.pathA.position == .zero)
                    guard let updated=model.analogPaths(target).first else {throw SD200Plan.changed}
                    model.editAnalogPath(a,row:updated,target:target)
                    model.devices.pair.shared=true
                    precondition(model.devices.pathA.position == .zero)
                    model.devices.preferred = .single
                    let single=model.analogPaths(target)
                    precondition(single.map(\.id)==["A"])
                    model.editAnalogPath(a,row:single[0],target:target)
                    precondition(model.devices.pathA==a)
                    let req=SD200Plan(target:target,action:single[0].action,position:model.devices.pathA.position)
                    let call=try req.arguments(before:state,folder:folder)
                    precondition(Array(call.suffix(a.position.arguments.count))==a.position.arguments)
                    commands+=1
                    model.sdSeconds=2
                    precondition(model.devices.pathA.position == .zero)
                    model.devices.preferred = .sharedInput
                    let joint=model.analogPaths(target)
                    precondition(joint.map(\.route)==[.send,.listen])
                    model.editAnalogPath(a,row:joint[0],target:target)
                    model.editAnalogPath(b,row:joint[1],target:target)
                    precondition(model.devices.sharedEdge.path(joint[0].profile,receiver:true)==a.position)
                    precondition(model.devices.pathB==b && model.devices.pathA.position == .zero)
                    model.devices.sharedEdge.setSteps(0)
                    if let estimate=DeskEdgeEstimate(model.devices.sharedEdge,profile:joint[0].profile) {
                        let both=SD200Plan(target:target,action:.jointInput,sense:estimate.choice,position:model.devices.pathB.position)
                        let shared=try both.arguments(before:state,folder:folder)
                        let tail=estimate.choice.arguments+["B","1","-3","ac0"]
                        precondition(estimate.choice.held==a.position && Array(shared.suffix(tail.count))==tail)
                        commands+=1
                    }
                    model.sdDisconnected=false
                    precondition(model.devices.pathB.position == .zero && model.devices.sharedEdge.offset0==0 &&
                                 model.devices.sharedEdge.ac1==false)
                    model.sdDisconnected=true
                    model.devices.preferred = .hardware
                    guard let edge=model.analogPaths(target).first,edge.route == .edge else {throw SD200Plan.changed}
                    model.editAnalogPath(a,row:edge,target:target)
                    precondition(model.devices.edgeA.path(edge.profile,receiver:true)==a.position)
                    precondition(model.devices.sharedEdge.offset0==0)
                    // Check real termination tokens on independent analog and local records.
                    let term=(preset.range(0)<=5000 ? 1:0) | (preset.range(1)<=5000 ? 2:0)
                    let n0=preset.range(0)==5000 ? 0:2, n1=preset.range(1)==5000 ? 0:-1
                    let biased=TomicPosition(n0,n1,acMask:1,loadMask:term)!
                    let path=SD200PathDraft(biased)
                    let load=term==0 ? []:[["","50r0","50r1","50r01"][term]]
                    let trailer=[String(n0),String(n1),"ac0"]+load
                    guard let latest=model.analogPaths(target).first,latest.route == .edge,
                          latest.id=="A",latest.allows(path) else {throw ScopeError("Edge path \(preset.field)")}
                    model.editAnalogPath(path,row:latest,target:target)
                    model.devices.edgeA.setSteps(0)
                    guard let measurement=DeskEdgeEstimate(model.devices.edgeA,profile:latest.profile),
                          measurement.choice.held==biased else {throw ScopeError("Edge estimate \(preset.field)")}
                    let trigger=SD200Plan(target:target,action:latest.action,sense:measurement.choice)
                    let cmd=try trigger.arguments(before:state,folder:folder)
                    let e=(biased.centered ? ["ac0"]+load:trailer)+[folder.path]
                    precondition(Array(cmd.suffix(e.count))==e)
                    commands+=1
                    model.devices.preferred = .local
                    precondition(model.devices.edgeA.offset0==0 && model.devices.edgeA.ac1==false)
                    guard let local=model.analogPaths(target).first,local.route == .local,
                          local.id=="A",local.allows(path) else {throw ScopeError("Local path \(preset.field)")}
                    model.editAnalogPath(path,row:local,target:target)
                    let localPlan=SD200Plan(target:target,action:local.action,position:model.devices.pathA.position)
                    let localCmd=try localPlan.arguments(before:state,folder:folder)
                    precondition(Array(localCmd.suffix(trailer.count))==trailer)
                    commands+=1
                    if term != 0 {termCommands+=2}
                    model.disconnectDevices()
                    model.editAnalogPath(a,row:edge,target:target)
                    precondition(model.devices.edgeA.offset0==0 && !model.sdDisconnected && !model.armed)
                }
            }
        }
        precondition(count==17280 && limits>0 && valid>0 && loaded>0 && commands==300 && termCommands>0)
        print("Analog edit checks:",count,"paths",limits,"outside limits",valid,"numeric",loaded,"terminated",commands,"command comparisons",termCommands,"with load tokens")
    }
}
