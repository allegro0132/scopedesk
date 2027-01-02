import AppKit
import Combine
import SwiftUI

/// No driver access. Exercise the same model that the main toolbar uses,
/// with exact service identities and verified pairs, including non-AB ports.
@MainActor enum ScopeGroupTests {
    static func rows(_ ports:[Int])->[FleetDevice] {
        ports.map {port in
            let id=FleetBinding(switchID:77,controller:78,port:port,registryID:UInt64(300+port),
                                serviceID:UInt64(800+port),bdf:"\(30+port):0:0")
            return device(id)
        }
    }
    static func device(_ id:FleetBinding)->FleetDevice {
        var row=FleetDevice(id:id,state:.ready,referenceLocked:true,canReset:true,
                            detail:"PXI_Clk10",version:TomicFrontPreset.current)
        row.front=TomicFrontPreset(rangeMV:1000,bandMHz:20)
        row.passiveSquare=true;row.supportsLiveBus=true;row.liveRefAvailable=true;row.supportsLiveIO2=true
        row.supportsLivePilot=true;row.supportsClockDetector=true
        row.recordMemory = .mib2048;row.passiveRate=true;row.freePosition=true
        row.recordDepths=true;row.recordGroups=true;row.recordRing=true
        row.routeCapacity=8;row.manualRound=1;row.edgeAvailable=true
        return row
    }
    static func console(_ rows:[FleetDevice])async->DeskFleetConsole {
        let result=DeskFleetConsole(inventory:{_ in rows},prepare:{_ in fatalError("Unexpected acquisition")})
        await result.refresh()
        return result
    }
    static func quadCommand(_ id:FleetBinding)throws {
        let reference=[QuadReference.command,"2","0x130","802"]
        for channel in 0...1 {
            for width in [20,175,300] {
                let args=reference+["ch\(channel)","band\(width)"]
                for tail in [[],["--save","example"],["--rearm"],["--rearm","--save","example"]] {
                    guard let request=QuadReference.Request(args+tail) else {fatalError("reference syntax")}
                    let settings=QuadReference.settings(id,one:request.one,band:request.band)
                    precondition(QuadReference.accepts(settings) && settings.input==channel &&
                                 settings.io.bandwidth==width && request.confirmReentry==tail.contains("--rearm") &&
                                 (request.destination != nil)==tail.contains("--save"))
                }
            }
        }
        for tail in [[],["ch1"],["ch2","band20"],["ch0","band500"],["ch1","band20","--save"],
                     ["ch1","band20","--save",""],["ch1","band20","--write","path"],
                     ["ch0","band300","--rearm","--rearm"],["ch1","band175","--rearm","--save"],
                     ["ch1","band175","--save","example","--rearm"]] {
            precondition(QuadReference.Request(reference+tail)==nil)
        }
        let base=["live-ref-fast","2","0x130","802","0","rising","40"]
        for channel in [0,1] {
            for n in LiveRefSettings.recordSizes {
                let s=try LiveRefCLI.recordSettings(base+[String(2*n),"1","pre25","band300","adc\(channel)"],id:id)
                precondition(s.samples==2*n && s.points==n && s.input==0 && s.io.oneChannel?.input==channel &&
                             s.io.bandwidth==300 && s.sampleBefore==2*s.visibleBefore && s.io.divider==1)
            }
        }
        let huge=try LiveRefCLI.recordSettings(base+["1073741824","1","pre50","pair","adc1"],id:id)
        precondition(huge.samples==1073741248 && huge.splitPair)
        let short=try LiveRefCLI.recordSettings(base+["8192","1","pre50","pair","adc0"],id:id)
        precondition(short.samples==8192 && short.grouped && !short.splitPair && short.armRecords==2)
        let normal=try LiveRefCLI.recordSettings(base+["4096","1","pre50","pair"],id:id)
        precondition(normal.grouped && normal.samples==4096 && normal.io.oneChannel==nil)
        for extra in [["8193","1","pre50","adc0"],["8192","1","pre50","adc2"],
                      ["8192","1","pre50","div2","adc1"],["8192","1","pre50","clk-out","adc1"],
                      ["8192","1","pre50","reject-hf","adc0"],["8192","1","pre50","adc0","adc1"]] {
            if let _=try? LiveRefCLI.recordSettings(base+extra,id:id) {fatalError("Invalid ADC option accepted")}
        }
    }
    /// Timing, DC and gain errors stay fixed when the input changes.
    /// Use a different order from the provisional decoder and a different
    /// signal on the deep record from the one used to fit coefficients.
    private static let testOrder=[1,3,0,2]
    private static func testWave(_ ps:Double)->Double {
        let t=ps*2*Double.pi*1e-6
        return 10+130*cos(22.43*t)+78*sin(108.71*t)+42*sin(286.13*t)
    }
    private static func quadFrame(_ s:LiveRefSettings,index:Int,profile:QuadCalibration?=nil)->LiveRefFrame {
        let ch=s.io.oneChannel!.input
        let ref=profile==nil
        let gain=[0.979,1.015,1/0.979,1/1.015],skew=[5.0,-14,11,-2],offset=[2.0,-1,3,-4]
        var words=[Int16](repeating:0,count:s.samples)
        for k in 0..<(s.samples/4) {
            for (phase,col) in testOrder.enumerated() {
                let ps=Double(k*800+phase*200)+skew[col]
                let tone=ref ? 225*cos((ps+Double(index*1137))*2*Double.pi*193.7e-6):testWave(ps)
                words[k*4+col]=Int16((gain[col]*tone+offset[col]).rounded())<<6
            }
        }
        let scales=(0...1).map {CenteredLevels.Scale(input:$0,columns:$0==ch ? OneChannel.order:[],
                                                      offsetDAC:32768,mvPerCode:0.9765625,zeroMV:0)}
        var header=[UInt64](repeating:0,count:s.headerWords)
        if ref {header[23]=UInt64(PXIeQuadReferenceTag)}
        let trigger=UInt64(index+1)*100_000
        header[15]=trigger
        header[14]=trigger-100_000
        let stamp=AnalogTiming(digitalStart:trigger-10_000,reference:trigger,divisor:1)
        var frame=LiveRefFrame(settings:s,ordinal:ref ? 1+index/2:3,scales:scales,activeMV:s.levelMV,
            rearmMV:s.levelMV-25,timing:stamp,header:header,bytes:words.withUnsafeBytes {Data($0)},
            tableSHA256:String(repeating:"0",count:64),event:.init(number:index%2+1,missed:0,run:0,
                record:index%2,armedUS:10,observedUS:trigger,readUS:trigger+1,publishedUS:trigger+2,
                dmaUS:1,transfers:1,backlog:0),quad:profile)
        if s.paged {frame.slotZero=Double(s.sampleBefore)+0.375;frame.slotIdentity=UUID()}
        return frame
    }
    private static func quadMeasurement(_ id:FleetBinding,_ input:Int,_ band:UInt32?)throws->QuadReference.Measurement {
        let s=QuadReference.settings(id,one:OneChannel(input)!,band:band)
        var reference=try QuadReference.Measurement(s,([quadFrame(s,index:0),quadFrame(s,index:1)],.init()))
        try reference.confirm(s,([quadFrame(s,index:2),quadFrame(s,index:3)],.init()))
        return reference
    }
    private static func quadFit(_ id:FleetBinding,_ input:Int)throws->QuadCalibration {
        let reference=try quadMeasurement(id,input,300)
        guard let model=reference.survey.candidate,model.qualified else {fatalError("synthetic reference")}
        precondition(model.order==testOrder)
        return model
    }
    private static func quadDetail(_ id:FleetBinding,_ input:Int)throws {
        let model=try quadFit(id,input)
        let s=LiveRefSettings(id:id,input:1-input,rising:true,steps:16,points:262144,hold:true,
            batch:true,quarter:2,io:LiveRefIO(oneChannel:OneChannel(input),bandMHz:300))
        let frame=quadFrame(s,index:0,profile:model),name=ScopeFrame.pairNames[input]
        let memory=MemoryRecord(frame)!
        var view=ScopeViewport(0..<memory.points)
        let overview=try DeepBufferView(memory,view:view,corrected:true)
        precondition(overview.detail==nil && overview.window.frame.channels==[name])
        precondition(overview.window.frame.metadata.details["adcOrder"]=="1,3,0,2")
        // Pan across the former 8192-sample cache boundary at maximum
        // detail. The larger quad filter must never shift the viewport.
        precondition(DeepBufferView.detailLimit==57184)
        for first in [8271,8272,8273,8192*17+8271] {
            view.set(first:first,count:DeepBufferView.detailLimit)
            let part=try DeepBufferView(memory,view:view,corrected:true)
            precondition(part.window.frame.first==first && part.window.frame.count==57184 &&
                         part.window.frame.metadata.details["quadCorrection"]=="true")
        }
        var last:DeepBufferView.Detail?
        var worst=0.0
        for first in [0,32768,32769,32770,32771,65535,65536,262144,memory.points-4096] {
            view.set(first:first,count:4096)
            let part=try DeepBufferView(memory,view:view,corrected:true,reusing:last)
            let page=part.window.frame
            precondition(page.count==4096 && page.channels==[name] && page.metadata.details["quadCorrection"]=="true")
            precondition(page.first==min(memory.points-4096-160,max(160,first)) && part.guide.band==nil)
            precondition(abs(part.guide.edge+Double(page.first)-memory.triggerSample)<1e-8)
            let y=page.values[name]!
            var sum=0.0
            for i in y.indices {
                let error=y[i]/frame.scales[input].mvPerCode-testWave(Double(page.first+i)*200)
                sum+=error*error
            }
            worst=max(worst,sqrt(sum/Double(y.count)))
            last=part.detail
        }
        let raw=try DeepBufferView(memory,view:view,corrected:false,reusing:last)
        precondition(raw.window.frame.first==memory.points-4096 &&
                     raw.window.frame.metadata.details["quadCorrection"]=="false")
        precondition(worst<0.34)
        print("Quad deep CH \(input): independent three-tone signal, four phases, both ends and raw restore, worst RMS \(worst) codes")
    }

    private static func coldQuad(_ id:FleetBinding,available:Bool=true)->FleetDevice {
        var row=FleetDevice(id:id,state:.cold,referenceLocked:false,canReset:true,detail:"",
                            version:TomicFrontPreset.current,routeCapacity:8)
        row.canChooseHardwareBand=available
        return row
    }
    private static func quadBand(_ id:FleetBinding,_ other:FleetBinding)async throws {
        let panel=await console([coldQuad(id),coldQuad(other,available:false)])
        let initial=panel.selected
        precondition(panel.initializationPreset(id).bandMHz==20)
        for band in [175,20,300] {
            panel.chooseHardwareBand(id,band)
            precondition(panel.initializationPreset(id)==TomicFrontPreset(rangeMV:1000,bandMHz:band))
            precondition(panel.preset(id).bandMHz==20 && panel.selected==initial && !panel.usingHardware)
        }
        panel.chooseHardwareBand(other,175)
        panel.chooseHardwareBand(id,500)
        precondition(panel.initializationPreset(other).bandMHz==20 && panel.initializationPreset(id).bandMHz==300)
        let rx=DeskLiveReceiver(id)
        precondition(!rx.selectSampling(OneChannel(0),on:panel.rows[0]))
        await panel.refresh(force:true)
        precondition(panel.initializationPreset(id).bandMHz==300)
        panel.toggle(id)
        panel.chooseHardwareBand(id,175)
        precondition(panel.initializationPreset(id).bandMHz==20)
        panel.toggle(id)
        precondition(panel.initializationPreset(id).bandMHz==300)
        // A manually prepared front has the quad protocol, but never
        // advertises the passive two-input ring or its group/depth flags.
        for band in [175,300,20] {
            var warm=device(id)
            warm.supportsOneRecord=true
            warm.supportsQuadReference=true
            warm.recordDepths=false;warm.recordGroups=false;warm.recordRing=false
            warm.liveAvailable=band==20
            warm.passiveRate=false
            warm.front=TomicFrontPreset(rangeMV:1000,bandMHz:band)
            let panel=await console([warm]),scope=DeskScopeGroup()
            scope.reconcile(panel)
            let receiver=scope.receivers[id]!
            for channel in 0...1 {
                precondition(scope.setSampling(OneChannel(channel),on:id,console:panel))
                precondition(receiver.connector==channel && receiver.settings.samples==2*receiver.points)
                precondition(receiver.pointChoices(panel,phase:false)==LiveRefSettings.recordSizes)
                precondition(scope.triggerRates(panel.selected,console:panel).isEmpty)
                receiver.selectConnector(1-channel)
                precondition(receiver.canCheckQuad(panel))
                for points in LiveRefSettings.recordSizes {
                    receiver.selectPoints(points)
                    for dual in [false,true] {
                        receiver.dual=dual
                        receiver.pairHoldoff = .us5000
                        let s=receiver.settings
                        precondition(s.io.bandwidth==band && s.samples==2*points && s.inputs==[channel])
                        precondition(s.input==1-channel && receiver.canArm(panel) && scope.reason(panel)==nil)
                        precondition(!RecordRing.usesPreparedReceiver(s,on:warm))
                        if dual {
                            let pair=try RecordGroupPlan(s,buffer:.init(policy:.fill,limit:2))
                            precondition(pair.capacity==2 && pair.source.samples==2*points)
                        } else {precondition(RecordRing.supports(s))}
                    }
                }
            }
            precondition(!panel.usingHardware && receiver.selectSampling(nil,on:warm))
            precondition(!receiver.fullSlot && receiver.settings.io.oneChannel==nil)
            // A compact two-input arm after 5 GS/s must not go through
            // the passive ring just because that protocol is published.
            receiver.dual=false
            for points in LiveRefSettings.sizes {
                receiver.selectPoints(points)
                let s=receiver.settings
                precondition(receiver.canArm(panel) && s.inputs==[0,1] && s.points==points)
                precondition(RecordRing.usesPreparedReceiver(s,on:warm)==(band==20))
                var automatic=warm
                automatic.recordRing=true;automatic.passiveTrigger=true
                precondition(!RecordRing.usesPreparedReceiver(s,on:automatic))
                var stale=warm
                stale.liveRefAvailable=false
                precondition(!RecordRing.usesPreparedReceiver(s,on:stale))
                stale=warm;stale.front=TomicFrontPreset(rangeMV:1000,bandMHz:175)
                precondition(!RecordRing.usesPreparedReceiver(s,on:stale))
                let deep=LiveRefSettings(id:id,input:s.input,rising:true,steps:16,points:1<<18,
                                         hold:true,batch:true,io:s.io)
                precondition(!RecordRing.usesPreparedReceiver(deep,on:warm))
                var divided=s;divided.io.divider=20
                precondition(!RecordRing.usesPreparedReceiver(divided,on:warm))
                var prepared=warm;prepared.passiveRate=true
                precondition(RecordRing.usesPreparedReceiver(divided,on:prepared)==(band==20))
            }
        }
        print("Manually prepared quad inputs: 192 plans at 20, 175 and 300 MHz, return to compact dual input, no acquisition")
    }

    static func quadReceiver()async throws {
        var devices=rows([2,7])
        try await quadBand(devices[0].id,devices[1].id)
        devices[0].supportsOneRecord=true
        devices[0].supportsQuadReference=true
        devices[0].extendedTriggerRates=true
        let panel=await console(devices),scope=DeskScopeGroup()
        scope.reconcile(panel)
        let row=devices[0],peer=devices[1],rx=scope.receivers[row.id]!
        let ordinary=scope.receivers[peer.id]!
        try quadCommand(row.id)
        for input in 0...1 {try quadDetail(row.id,input)}
        precondition(!ordinary.selectSampling(OneChannel(0),on:peer))
        precondition(!rx.selectSampling(OneChannel(0),on:peer))
        scope.setTriggerRate(2,on:row.id,plan:panel.selected,console:panel)
        precondition(rx.io.divider==2)
        precondition(scope.setSampling(OneChannel(1),on:row.id,console:panel))
        precondition(scope.setSampling(nil,on:row.id,console:panel) && rx.io.divider==2)
        rx.io.divider=RollingRate.mb80.divisor
        rx.selectConnector(3)
        precondition(!rx.canCheckQuad(panel))
        precondition(!rx.selectSampling(OneChannel(0),on:row))
        rx.selectConnector(0)
        rx.io.clockOut=true
        precondition(!rx.selectSampling(OneChannel(0),on:row))
        rx.io.clockOut=false
        for input in [1,0,1] {
            precondition(scope.setSampling(OneChannel(input),on:row.id,console:panel))
            let sources=HardwareTriggerSource.choices([rx,ordinary],console:panel,current:rx)
            precondition(rx.connector==input && sources.filter {$0.card==row.id}.map(\.connector)==[input])
            precondition(scope.triggerRates(panel.selected,on:row.id,console:panel).isEmpty)
            precondition(scope.triggerRates(panel.selected,on:peer.id,console:panel).contains(125))
            scope.setTriggerRate(125,plan:panel.selected,console:panel)
            precondition(ordinary.io.divider==1)
            precondition(rx.io.divider==1 && rx.settings.inputs==[input] && rx.rateHz==5e9)
            // The low-level diagnostic path can still capture on the other
            // comparator, for replaying and checking earlier CLI archives.
            rx.selectConnector(1-input)
            rx.selectConnector(2)
            precondition(rx.input==1-input && rx.io.oneChannel?.input==input && rx.io.source == .local)
            precondition(rx.canCheckQuad(panel) && !ordinary.canCheckQuad(panel) && !rx.running)
            precondition(rx.quadSurvey==nil && rx.quadNote==nil && !rx.checkingQuad)
            for points in LiveRefSettings.recordSizes {
                rx.selectPoints(points)
                for paired in [false,true] {
                    rx.dual=paired
                    rx.pairHoldoff = .us5000
                    precondition(rx.canArm(panel) && scope.reason(panel)==nil)
                    precondition(rx.recordShape.points==points*2 && rx.settings.grouped==paired)
                    precondition(abs(rx.recordSeconds-Double(points)/2.5e9)<1e-14)
                }
            }
        }
        precondition(panel.claimSquare(row.id))
        precondition(!rx.canArm(panel) && !rx.canCheckQuad(panel) && scope.reason(panel) != nil)
        panel.releaseSquare(row.id)
        precondition(panel.claimSquare(peer.id))
        precondition(rx.canArm(panel) && rx.canCheckQuad(panel) && scope.reason(panel) != nil)
        panel.releaseSquare(peer.id)
        precondition(rx.canArm(panel) && rx.canCheckQuad(panel) && scope.reason(panel)==nil)
        let key=ScopeInput(card:row.id,channel:1)
        scope.select(row.id,console:panel)
        precondition(scope.activeInputs(panel.selected).count==3 && scope.analysisInput(panel.selected)==key)
        precondition(scope.activeInputs(panel.selected,rolling:true).count==4)
        // Both controls share the hardware page. A software stream edit
        // must not change the ADC clock, trigger source or hardware depth.
        let before=rx.settings
        scope.changeStream(row.id,console:panel,rate:.mb200)
        scope.changeStream(row.id,console:panel,window:2048)
        scope.reconcile(panel)
        let rolling=panel.selected.members.first {$0.id==row.id}!
        precondition(rolling.rate == .mb200 && rolling.windowMiB==2048 && rx.settings==before &&
                     rx.rateHz==5e9 && !rx.running && !panel.usingHardware)
        scope.choose(.shared,console:panel)
        precondition(scope.mode(panel.selected) == .independent)
        ordinary.selectPoints(4096)
        ordinary.history=try RecordWindowTests.run(ordinary.settings,1...1,capacity:4)
        rx.dual=false
        for depth in [16384,262144] {
            rx.selectPoints(depth)
            rx.history=try RecordWindowTests.run(rx.settings,1...2,capacity:4)
            try await FleetDesktopTests.awaitState {ordinary.preview != nil && (rx.fullSlot || rx.preview?.frame.settings==rx.settings)}
            let scene=scope.scene(panel.selected),sampler=ScopeSampler()
            let lines=try await sampler.read(scene,window:.init(lower:-6,upper:6))
            precondition(lines.count==3 && lines[key]?.clock.stepNS==0.2 && lines[key]?.clock.samples==depth*2)
            precondition(lines[ScopeInput(card:row.id,channel:0)]==nil)
            if let record=rx.windowedRecord {
                let v=try DeepBufferView(record,view:ScopeViewport(0..<record.points),corrected:false)
                let page=try DeskPage(v.window.frame,bins:v.window.bins,scales:record.arm.scales)
                let name=ScopeFrame.pairNames[1]
                precondition(page.frame.channels==[name] && page.moments[name]?.second==true)
                precondition(page.moments[name]?.zero==3 && v.guide.band==nil)
            } else {
                let clip=try DeskFeed.Clip(reference:rx.preview!)
                precondition(clip.reference?.band==nil && clip.scales?.first?.input==1 && clip.frame.channels==[ScopeFrame.pairNames[1]])
                precondition(clip.frame.intervalS==rx.settings.io.sampleNS*1e-9)
            }
        }
        precondition(rx.selectSampling(nil,on:row))
        precondition(rx.io.divider==RollingRate.mb80.divisor && rx.settings.inputs==[0,1])
        precondition(scope.activeInputs(panel.selected).count==3) // the display is still frozen on CH 1
        print("Scope group: four-core ADC selection, rate restore, all depths, mixed cards and CH 1 only passed")
    }

    static func run()async throws {
        precondition(!["LiveLoadProtocol":1].hasLiveActivity("LiveLoadProtocol"))
        precondition(["LiveLoadProtocol":2].hasLiveActivity("LiveLoadProtocol"))
        var loaded=rows([2])[0]
        loaded.supportsLiveLoad=true
        let loads=await console([loaded]),loadGroup=DeskScopeGroup()
        for mask in [1,2,3,0] {
            loads.edit {$0.members[0].loadMask=mask==0 ? nil:mask}
            loadGroup.reconcile(loads)
            let s=loadGroup.receivers[loaded.id]!.settings
            precondition(s.loadMask==mask && s.choice != nil)
            let inputs=ScopeInput.list([loaded.id])
            precondition(inputs.map {$0.impedance(mask:mask)} ==
                [mask & 1 == 0 ? "1 MΩ":"50 Ω",mask & 2 == 0 ? "1 MΩ":"50 Ω"])
            let key=s.choice!.key
            precondition(key>>26==mask)
            if mask != 0 {
                precondition(UInt32(truncatingIfNeeded:s.recordRoute!)==UInt32(0x50460000+mask))
                precondition((try? s.request(1))==nil)
            }
            let saved=try RecordFile.Setup(s).settings()
            precondition(saved.loadMask==mask)
        }
        loads.edit {$0.members[0].loadMask=1}
        loadGroup.reconcile(loads)
        let loadedRX=loadGroup.receivers[loaded.id]!
        precondition(loadGroup.reason(loads)==nil)
        loadedRX.io.bandMHz=175
        precondition(loadGroup.reason(loads)==L("For 50 Ω on {0}, set bandwidth to 20 MHz.",loaded.id.label))
        loadedRX.io.bandMHz=nil
        loadedRX.io.source = .trig
        precondition(loadGroup.reason(loads)==L("For 50 Ω on {0}, trigger on CH0 or CH1.",loaded.id.label))
        loadedRX.io.source = .local
        precondition(loadGroup.reason(loads)==nil)
        var pairRows=rows([2,3])
        for i in pairRows.indices {
            pairRows[i].supportsLiveLoad=true
            pairRows[i].supportsRecordLoad=true
        }
        let coupled=await console(pairRows),routed=DeskScopeGroup()
        routed.reconcile(coupled)
        if coupled.selected.members.count==1 {routed.toggle(pairRows[1].id,console:coupled)}
        coupled.edit {plan in
            for i in plan.members.indices {plan.members[i].loadMask=i+1}
        }
        routed.reconcile(coupled)
        routed.choose(.shared,console:coupled)
        let sourceRX=routed.selected(coupled.selected)!
        let linkedLoad=sourceRX.busPlan!
        precondition(linkedLoad.source.grouped && linkedLoad.listener.grouped && linkedLoad.source.loadMask != linkedLoad.listener.loadMask)
        precondition(routed.reason(coupled)==nil && sourceRX.phaseRecordSupported)
        var highZLead=linkedLoad.source
        highZLead.io.bus=nil
        highZLead.io.bandMHz=300
        highZLead.loadMask=0
        let listenerOnly=try LiveBusPlan(highZLead,listener:linkedLoad.listener.id,listenerLoad:2)
        precondition(listenerOnly.listener.io.bandwidth==300 && listenerOnly.listener.loadMask==2 &&
                     listenerOnly.source.loadMask==0 && listenerOnly.source.grouped)
        for band:UInt32? in [nil,175,300] {
            for mask in 1...3 {
                for channel in 0...1 {
                    var request=loadedRX.settings
                    request.io.bandMHz=band
                    request.loadMask=mask
                    request.io.oneChannel=OneChannel(channel)
                    precondition(RecordRing.supports(request))
                    var decoded:UInt32=0
                    precondition(pxieRecordLoadDecode(UInt32(truncatingIfNeeded:request.recordRoute!),&decoded)==mask && decoded==request.io.key)
                    request.io.oneChannel=nil
                    request.io.source = .trig
                    precondition(RecordRing.supports(request))
                    request.io.clockOut=true
                    precondition(request.choice==nil)
                }
            }
        }
        let loadedInputs=ScopeInput.list([loaded.id])
        loads.edit {$0.members[0].loadMask=3}
        loadGroup.reconcile(loads)
        loadGroup.requestLive(loads)
        loadGroup.restoreHighImpedance(loadedInputs[0],console:loads)
        precondition(loads.selected.members[0].loadMask==3)
        loadGroup.cancelLive()
        loadGroup.restoreHighImpedance(loadedInputs[0],console:loads)
        precondition(loads.selected.members[0].loadMask==2 && loadGroup.receivers[loaded.id]?.liveLoad==2)
        loadGroup.restoreHighImpedance(loadedInputs[1],console:loads)
        precondition(loads.selected.members[0].loadMask==nil && loadGroup.receivers[loaded.id]?.liveLoad==0)
        try await quadReceiver()
        let list=rows([9,2,12,7]),a=list[0].id,b=list[1].id,c=list[2].id,d=list[3].id
        let solo=await console([list[0]]),scope=DeskScopeGroup()
        scope.reconcile(solo)
        precondition(solo.selected.members.map(\.id)==[a] && scope.focus(solo.selected)==a)
        precondition(scope.reason(solo)==nil && scope.armers(solo.selected).count==1)
        scope.choose(.phase,console:solo)
        precondition(scope.mode(solo.selected) == .independent)
        scope.toggle(a,console:solo)
        await solo.refresh()
        precondition(solo.selected.members.isEmpty && scope.reason(solo) != nil)
        scope.toggle(a,console:solo)
        precondition(scope.reason(solo)==nil)
        let many=await console(list)
        scope.reconcile(many)
        precondition(scope.armers(many.selected).count==4)
        precondition(LiveRefSettings.dividers(extended:false).count==16)
        precondition(LiveRefSettings.dividers(extended:true).count==25)
        let allPlan=many.selected
        let fit=LiveWindowBudget.fit(allPlan,available:24<<30,remaining:12<<30,limit:{_ in 2048})!
        precondition(fit.members.allSatisfy {$0.windowMiB==2048})
        let capped=LiveWindowBudget.fit(allPlan,available:24<<30,remaining:12<<30,limit:{_ in 64})!
        precondition(capped.members.allSatisfy {$0.windowMiB==64})
        let small=LiveWindowBudget.fit(allPlan,available:2<<30,remaining:12<<30,limit:{_ in 2048})!
        precondition(small.reservedBytes<=1<<30 && small.members.allSatisfy {$0.windowMiB<256})
        precondition(LiveWindowBudget.fit(allPlan,available:0,remaining:12<<30,limit:{_ in 2048})==nil)
        let mixed=LiveWindowBudget.fit(allPlan,available:24<<30,remaining:12<<30,limit:{$0==c ? 64:512})!
        precondition(mixed.members.allSatisfy {$0.windowMiB==($0.id==c ? 64:512)})
        let suite="ScopeTests."+UUID().uuidString
        let defaults=UserDefaults(suiteName:suite)!
        defaults.set(256,forKey:LiveWindowBudget.key)
        defaults.set(32,forKey:LiveWindowBudget.key(for:c))
        precondition(LiveWindowBudget.limit(for:c,defaults:defaults)==32 && LiveWindowBudget.limit(for:a,defaults:defaults)==256)
        defaults.removePersistentDomain(forName:suite)
        scope.setPoints(4096,on:d,plan:allPlan,console:many)
        precondition(scope.cards(allPlan).allSatisfy {$0.points==($0.id==d ? 4096:16384)})
        scope.setPoints(16384,on:d,plan:allPlan,console:many)
        scope.toggle(c,console:many)
        scope.setPoints(65536,on:d,plan:allPlan,console:many)
        precondition(scope.cards(many.selected).allSatisfy {$0.points==16384})
        let withoutC=many.selected
        scope.setPoints(4096,on:c,plan:withoutC,console:many)
        precondition(many.selected==withoutC && scope.pointReceiver(c,in:withoutC)?.points==4096)
        scope.toggle(c,console:many)
        precondition(scope.pointReceiver(c,in:many.selected)?.points==4096)
        scope.setPoints(16384,on:c,plan:many.selected,console:many)
        scope.toggle(c,console:many)
        scope.toggle(b,console:many)
        scope.select(d,console:many)
        many.change(a,rate:.mb4,window:16)
        many.change(d,rate:.mb200,window:32)
        let rx=scope.receivers[d]!,peer=scope.receivers[a]!
        rx.selectPoints(65536);rx.input=1;rx.rising=false;rx.steps=16
        rx.dual=true;rx.pairHoldoff=InputHoldoff.allCases.last!
        peer.io.divider=RollingRate.mb80.divisor
        let x=rx.settings,y=peer.settings
        precondition(scope.focus(many.selected)==d && scope.reason(many)==nil)
        scope.choose(.shared,console:many)
        precondition(many.selected.ordered.map(\.id)==[d,a])
        precondition(scope.armers(many.selected).map(\.id)==[d])
        precondition(rx.listenerID==a && rx.busPlan?.listener.dual==true && scope.reason(many)==nil)
        let common=LiveWindowBudget.fit(many.selected,available:24<<30,remaining:12<<30,limit:{$0==a ? 32:512})!
        precondition(common.members.allSatisfy {$0.windowMiB==32})
        precondition(scope.pointReceiver(c,in:many.selected)?.id==c && scope.canSetPoints(c,console:many))
        for n in LiveRefSettings.recordSizes {
            scope.setPoints(n,on:d,plan:many.selected,console:many)
            precondition(scope.pointReceiver(a,in:many.selected)===rx)
            scope.setPoints(4096,on:a,plan:many.selected,console:many)
            precondition(peer.points==y.points)
            precondition(rx.busPlan?.listener.points==n && scope.reason(many)==nil)
        }
        rx.selectPoints(x.points)
        scope.choose(.phase,console:many)
        precondition(scope.mode(many.selected) == .phase && scope.heldSession(many)==nil)
        precondition(scope.reason(many) != nil && !scope.start(many,once:true) && !scope.anyRunning)
        precondition(scope.supportsAlignment(many) && rx.phaseRecordSupported)
        precondition(rx.pointChoices(many,phase:true)==LiveRefSettings.sizes)
        scope.setPoints(1<<18,on:d,plan:many.selected,console:many)
        precondition(rx.points==x.points)
        for n in LiveRefSettings.recordSizes {
            rx.selectPoints(n)
            precondition(rx.phaseRecordSupported == LiveRefSettings.sizes.contains(n))
            if !rx.phaseRecordSupported {
                precondition(scope.reason(many)?.contains("2.5 GS/s")==true && rx.normalAfterAlignment(many)==nil)
            }
        }
        rx.selectPoints(x.points)
        rx.io.divider=RollingRate.mb80.divisor
        precondition(!rx.phaseRecordSupported && scope.reason(many)?.contains("2.5 GS/s")==true)
        rx.io.divider=1
        scope.select(a,console:many)
        precondition(scope.mode(many.selected) == .phase && scope.heldSession(many)==nil)
        precondition(peer.listenerID==d && rx.listenerID==nil)
        precondition(peer.points==x.points && peer.dual && peer.pairHoldoff==x.holdoff)
        precondition(peer.io.divider==x.io.divider && peer.input==y.input && peer.steps==y.steps)
        peer.selectPoints(1048576)
        peer.pretrigger=275
        scope.choose(.independent,console:many)
        precondition(many.selected.members.map(\.rate)==[.mb4,.mb200])
        precondition(rx.settings==x && peer.settings==y && peer.listenerID==nil)
        scope.choose(.shared,console:many)
        precondition(peer.points==1048576 && peer.pretrigger==275 && peer.dual)
        scope.select(d,console:many)
        precondition(rx.points==1048576 && rx.pretrigger==275 && rx.input==x.input && rx.steps==x.steps)
        scope.choose(.independent,console:many)
        precondition(rx.settings==x && peer.settings==y)
        scope.select(a,console:many)
        scope.toggle(b,console:many)
        scope.choose(.shared,console:many)
        precondition(many.selected.buffer?.analog==true && many.selected.members.count==3)
        precondition(scope.armers(many.selected).isEmpty && scope.reason(many)==nil)
        scope.choose(.phase,console:many)
        precondition(scope.mode(many.selected) == .shared)
        scope.toggle(b,console:many)
        precondition(scope.mode(many.selected) == .shared && peer.listenerID==d)
        scope.toggle(d,console:many)
        precondition(scope.mode(many.selected) == .independent && peer.listenerID==nil)
        var wired=Array(list.prefix(2))
        for i in wired.indices {wired[i].passiveTrigger=true}
        let passive=await console(wired)
        let pair=DeskScopeGroup()
        pair.reconcile(passive)
        pair.choose(.phase,console:passive)
        precondition(!pair.supportsAlignment(passive) && !pair.start(passive,once:true))
        precondition(passive.selected.members.count==2 && !pair.anyRunning)
        pair.choose(.shared,console:passive)
        precondition(pair.reason(passive)==nil)
        try await discovery(Array(list.prefix(2)))
        try await idlePoll(Array(list.prefix(2)))
        try await replacement(list)
        try await geometry(list)
        await streamSelection(list)
        await streamBudget()
        for width in [CGFloat(752),840,900,1100,1350] {
            let columns=TimeReadoutColumns(width:width,count:4)
            let leading:CGFloat=columns.stacked ? 105:220
            precondition(32+leading+4*columns.channel+75<=width)
            precondition(columns.channel>=134 && columns.channel<=202)
            precondition(columns.stacked == (width<900))
        }
        precondition(TimeReadoutColumns(width:752,count:18).channel==134)
        try await recordingSelection()
        try await stoppedFrames()
        try await frozenTriggers()
        try await softwareEntries()
        try await recordFromStopped()
        try await recordTriggered()
        try await quickSelection()
        try await squareOwnership()
        try await hotRates()
        try ramAndWriter()
        try await sharedLivePages()
        try await sharedLiveGates()
        try await sharedLiveLevels()
        try await largeLiveGates()
        try await rollingBands(a)
        try await singleStreams(a)
        cursorBoundaries(a)
        try await stackedHistory()
        triggerMotion()
        try await triggerReposition()
        trackpadPinch()
        if let fixture=ProcessInfo.processInfo.environment["SCOPEDESK_TEST_GROUP_RECEIPTS"] {
            try await groupReceipts(fixture)
        }
        print("Scope group: single, arbitrary ports, 16 lengths, independent rates, shared source reversal, phase guard, hot replacement, common timeline")
    }

    private static func streamBudget()async {
        let devices=rows([2,3,4]).map { device in
            var row=device
            row.supportsSingleLive=true
            row.supportsRollingD27=true
            return row
        }
        let panel=await console(devices)
        let a=devices[0].id,b=devices[1].id,c=devices[2].id
        func maxRate(_ expected:RollingRate,on id:FleetBinding?=nil) {
            let rates=panel.streamRates(panel.selected,on:id)
            precondition(rates.last==expected,"Expected \(expected), got \(rates)")
        }
        maxRate(.mb125)
        panel.toggle(c)
        maxRate(.mb278)
        for pin in [a,b] {
            for input in [0,1] {
                panel.edit {plan in
                    for i in plan.members.indices {plan.members[i].liveInput=plan.members[i].id==pin ? input:nil}
                }
                maxRate(.mb370)
                precondition(abs(RollingRate.mb370.samplesPerSecond*6-RollingRate.mb556.bytesPerSecond)<0.001)
            }
        }
        panel.edit {plan in for i in plan.members.indices {plan.members[i].liveInput=nil} }
        maxRate(.mb278)
        panel.edit {$0.timing = .sharedStart;$0.source=b}
        maxRate(.mb278,on:b)
        panel.edit {$0.timing = .independent}
        panel.toggle(b)
        maxRate(.mb556)
        panel.edit {$0.members[0].liveInput=1}
        maxRate(.singleD9)
        panel.change(a,rate:.singleD9)
        panel.toggle(b)
        maxRate(.mb370)
        precondition(panel.selected.members[0].rate == .singleD12 && panel.selected.members[1].rate == .mb80)
        panel.change(b,rate:.mb20)
        maxRate(.singleD10,on:a)
        panel.edit {$0.members[1].liveInput=0}
        maxRate(.mb556)
        panel.change(a,rate:.singleD10)
        maxRate(.mb80,on:b)
        panel.edit {$0.members[0].liveInput=nil}
        precondition(panel.selected.liveBytesPerSecond!<=RollingRate.mb556.bytesPerSecond)
        var stale=panel.selected
        stale.members[0].rate = .mb667
        precondition(panel.reason(stale) != nil)
        print("Live link: 1–3 cards, dual, mono, mixed, shared start, peer load, topology changes and stale plans passed")
    }

    private static func streamSelection(_ rows:[FleetDevice])async {
        let panel=await console(Array(rows.prefix(2))),scope=DeskScopeGroup()
        let a=rows[0].id,b=rows[1].id
        scope.reconcile(panel)
        scope.changeStream(a,console:panel,rate:.mb4,window:16)
        scope.changeStream(b,console:panel,rate:.mb250,window:64)
        let original=panel.selected
        precondition(scope.focus(original)==b)
        scope.choose(.shared,console:panel,rolling:true)
        let linked=panel.selected
        precondition(linked.source==b && linked.members.allSatisfy {$0.rate == .mb250 && $0.windowMiB==64})
        scope.changeStream(a,console:panel,rate:.mb20,window:1)
        precondition(panel.selected==linked)
        scope.select(a,console:panel)
        precondition(panel.selected.source==a && panel.selected.members==linked.members)
        scope.changeStream(a,console:panel,rate:.mb80,window:32)
        precondition(panel.selected.members.allSatisfy {$0.rate == .mb80 && $0.windowMiB==32})
        scope.choose(.independent,console:panel,rolling:true)
        precondition(panel.selected==original)
        scope.changeStream(b,console:panel,rate:.mb667)
        scope.choose(.shared,console:panel,rolling:true)
        precondition(panel.selected.source==b && panel.selected.members.allSatisfy {$0.rate == .mb80 && $0.windowMiB==64})
        scope.toggle(a,console:panel,rolling:true)
        precondition(panel.selected.timing == .independent && panel.selected.members.first?.rate == .mb526)
        print("Rolling selection: second source, common window, listener edit refusal, rate fallback and independent restore passed")
    }

    /// A complete block on each independent input, with distinct physical
    /// identities but exactly the same plan name and byte count on every run.
    private final class Burst:FleetPreview {
        let plan:FleetPlan
        let memories:[FleetBinding:RollingMemory]
        let stopped=DispatchSemaphore(value:0)
        let failures=[FleetBinding:String]()
        let fractions=[FleetBinding:Double]()
        let finished=Set<FleetBinding>()
        let backlogged:FleetBinding?
        let minimumSamples:Int
        init(_ plan:FleetPlan,memories:[FleetBinding:RollingMemory]=[:],backlogged:FleetBinding?=nil,minimumSamples:Int=0) {
            self.minimumSamples=minimumSamples
            self.plan=plan;self.memories=memories;self.backlogged=backlogged
        }
        private func lag(_ member:FleetPlan.Member)->RollingBacklog {
            RollingBacklog(member.id==backlogged ? RollingBacklog.limit:2304)
        }
        func stop(_ member:FleetBinding?) {stopped.signal()}
        func acquire()throws->FleetArchive {
            let blocks=try plan.members.map {member -> RollingMemory in
                let rate=member.rate,n=rate.block,lag=self.lag(member)
                let memory=try memories[member.id] ?? RollingMemory(rate:rate,capacityMiB:member.windowMiB,sampledInput:member.liveInput)
                var data=Data(count:n)
                data.withUnsafeMutableBytes { (raw:UnsafeMutableRawBufferPointer) in
                    let v=raw.bindMemory(to:Int16.self)
                    if member.liveInput != nil {
                        for i in v.indices {v[i]=Int16(i%512-256)<<6}
                    } else {
                        for i in 0..<n/4 {
                            let code=Int16(i%8192/16-256)<<6
                            v[2*i]=code;v[2*i+1] = -code
                        }
                    }
                }
                // Feed at least one complete display span before parking the
                // synthetic producer. Large RAM windows need several blocks.
                let span=max(minimumSamples,DeskFeed.initialSpan(capacityBytes:memory.capacity))*memory.bytesPerSample
                let frames=memories.isEmpty ? 1:(span+n-1)/n
                for i in 0..<frames {
                    try memory.append(data,tail:Data(),at:UInt64(i*n),frames:i+1,highWater:1,
                                      us:UInt64(40000*(i+1)/frames),backlog:lag) {true}
                }
                return memory
            }
            if !memories.isEmpty {
                precondition(stopped.wait(timeout:.now()+20) == .success,"Software entry had no stop")
            }
            let tracks=try zip(plan.members,blocks).map {member,memory in
                let rate=member.rate,n=memory.progress.retained,lag=self.lag(member)
                let r=RollingReceipt(card:"A",registryID:"0x"+String(member.id.registryID,radix:16),
                    version:TomicFrontPreset.current,round:1,rate:rate,capacityBytes:memory.capacity,
                    retainedBytes:n,acquiredBytes:UInt64(n),firstGroup:0,droppedFromHistory:0,
                    frames:n/rate.block,laps:0,peakOutstanding:1,maximumMasterUS:350,startCursor:128,previousStop:0,
                    finalCursor:UInt64(n+8192)+lag.latestBytes,stopCursor:UInt64(n+16384)+lag.latestBytes,elapsedUS:40000,elapsedHostUS:40200,
                    nominalBytesPerSecond:member.bytesPerSecond,measuredBytesPerSecond:Double(n)*25,
                    sampleIntervalNS:rate.period*0.5,centers:[32000,33000],restored:true,backlog:lag,sampledInput:member.liveInput)
                memory.requestStop()
                try memory.seal(r)
                return FleetRecording.Track(id:member.id,recording:try SD200LiveRecording(memory:memory,scale:nil))
            }
            return .live(try FleetRecording(plan:plan,tracks:tracks))
        }
    }
    private static func recordedPanel()async throws->DeskFleetConsole {
        let devices=rows([2,3])
        let panel=DeskFleetConsole(inventory:{_ in devices},prepare:{plan in
            let memories=try Dictionary(uniqueKeysWithValues:plan.members.map {
                ($0.id,try RollingMemory(rate:$0.rate,capacityMiB:$0.windowMiB))
            })
            return Burst(plan,memories:memories)
        })
        await panel.refresh()
        for number in 1...2 {
            panel.start()
            precondition(panel.usingHardware && panel.displayedRecording==nil)
            try await FleetDesktopTests.awaitState {panel.running[panel.selected.id] != nil}
            precondition(panel.keeping.isEmpty)
            panel.keepOnStop(true,group:panel.selected.id)
            panel.stop(panel.selected.id)
            try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
            precondition(panel.records.count==number && panel.displayedRecording?.number==number,
                         panel.notice ?? "Missing recording")
        }
        return panel
    }
    private static func rollingTimeout() {
        let method=RollingRate.singleD9.selector(for:1)!
        let old=["RollingRound":3,"RollingStop":128]
        let fault=["RollingRound":4,"RollingPrevious":128,"RollingMethod":Int(method),
                   "RollingReady":0,"RollingStage":5,"RollingFailure":7,"RollingIssue":0,
                   "PCICommand":0,"RollingRetained":0,"RollingRestored":1,"RollingReturned":1,
                   "RollingFrames":1923,"RollingHighWater":4,"RollingPacePending":4,
                   "RollingPaceGapUS":Int(PXIeRollingWindowUS(method))+1500]
        func detail(_ override:[String:Int]=[:])->String? {
            FleetNative.rollingTimeout(old,fault.merging(override) {_,b in b},selector:method)
        }
        let full=detail(),caughtUp=detail(["RollingPacePending":0])
        precondition(full != nil && caughtUp != nil && full != caughtUp)
        for (key,bad) in ["RollingRound":3,"RollingPrevious":0,
                          "RollingMethod":Int(RollingRate.singleD9.selector(for:0)!),
                          "RollingReady":1,"RollingStage":12,"RollingFailure":0,"RollingIssue":3,
                          "PCICommand":2,"RollingRetained":1,"RollingRestored":0,"RollingReturned":0,
                          "RollingFrames":3,"RollingHighWater":3,"RollingPacePending":5,"RollingPaceGapUS":249999] {
            precondition(detail([key:bad])==nil,key)
        }
        for key in fault.keys {
            var absent=fault
            absent[key]=nil
            precondition(FleetNative.rollingTimeout(old,absent,selector:method)==nil,key)
        }
    }
    private static func streamMeters(_ a:FleetBinding,_ b:FleetBinding)async throws {
        rollingTimeout()
        let initial=FleetPlan(id:UUID(),name:"Two packed inputs",members:[
            .init(id:a,rate:.mb556,windowMiB:16,liveInput:0),
            .init(id:b,rate:.mb556,windowMiB:16,liveInput:1)])
        let run=try DeskRateRun(initial) {child in
            let card=child.members[0]
            let ring=try RollingMemory(rate:card.rate,capacityMiB:card.windowMiB,sampledInput:card.liveInput)
            return Burst(child,memories:[card.id:ring],backlogged:b)
        }
        func tick()->[DeskStreamReading] {DeskStreamReading.snapshot(run,order:[a,b])}
        let empty=tick()
        precondition(empty.map(\.id)==[a,b] && empty.allSatisfy {$0.seconds==0 && $0.warning==nil})
        let task=Task.detached {try run.acquire()}
        try await FleetDesktopTests.awaitState {tick().allSatisfy {$0.seconds>0}}
        let before=tick()
        precondition(before[0].warning==nil && before[1].warning != nil && !before[1].finished)
        let original=run.memories
        precondition(initial.members[0].matchesLive(original[a]!) && !initial.members[0].matchesLive(original[b]!))
        for changed in [0,1] {
            var wrong=initial
            wrong.members[0].rate = .singleD9
            wrong.members[changed].liveInput=1-changed
            do {try run.change(wrong,pins:[a]);preconditionFailure("A rate edit replaced the input")} catch {}
            precondition(run.plan==initial && run.memories[a]===original[a] && run.memories[b]===original[b])
            precondition(original.values.allSatisfy {!$0.stopRequested})
        }
        run.stop(b)
        try await FleetDesktopTests.awaitState {tick()[1].finished}
        let frozen=tick()[1]
        precondition(frozen.warning != nil && frozen.warning != before[1].warning)
        var next=initial
        next.members[0].rate = .singleD9
        try run.change(next,pins:[a])
        try await FleetDesktopTests.awaitState {run.plan==next && tick()[0].seconds>0}
        let active=tick()
        precondition(active[0].progress.sampledInput==0 && !active[0].finished && active[0].warning==nil)
        precondition(active[0].seconds==Double(active[0].progress.samples)/RollingRate.singleD9.samplesPerSecond)
        precondition(active[1].finished && active[1].seconds==frozen.seconds && active[1].progress.sampledInput==1)
        precondition(active[1].progress.throughput==frozen.progress.throughput && active[1].warning==frozen.warning)
        run.stop(nil)
        _=try await task.value
        precondition(tick().allSatisfy(\.finished))
        print("Live meters: independent backlog stop, frozen peer and packed 138.89 → 277.78 MS/s clock change passed")
    }

    private static func hotRates()async throws {
        let devices=rows([2,3]),a=devices[0].id,b=devices[1].id
        try await streamMeters(a,b)
        // Hold the first block after a rate change. The old serial is
        // nonzero but no history may be built against its sample interval.
        let screen=DeskModel()
        // The switching session holds the old ring through the first ACK.
        var retained=[RollingMemory]()
        defer {withExtendedLifetime(retained) {}}
        var expected=65536
        for rate in [RollingRate.mb80,.mb200,.mb80] {
            let ring=try RollingMemory(rate:rate,capacityMiB:16)
            retained.append(ring)
            let reader=DeskFeedReader(source:.rolling(ring,"A"),samples:8192,estimate:false,held:false)
            let follow=Task {await reader.follow(screen,wiring:nil) {if let issue=$0 {fatalError(issue)}}}
            try await Task.sleep(nanoseconds:150_000_000)
            precondition(screen.analysisSamples==nil && screen.historyView==nil,"Early history at divisor \(rate.divisor)")
            precondition(screen.liveWindowSamples(capacityBytes:ring.capacity)==expected)
            let n=rate.block,span=max(expected,DeskFeed.initialSpan(capacityBytes:ring.capacity))*4
            for i in 0..<max(1,(span+n-1)/n) {
                try ring.append(Data(count:n),tail:Data(),at:UInt64(i*n),frames:i+1,highWater:1,
                                us:UInt64(i+1)*40000,backlog:RollingBacklog(2304)) {true}
            }
            try await FleetDesktopTests.awaitState {
                screen.analysisSamples != nil && abs((screen.frame.intervalS ?? 0)*rate.samplesPerSecond-1)<1e-6
            }
            precondition(screen.analysisSamples==expected)
            try await FleetDesktopTests.awaitState {screen.retainedSamples==expected}
            follow.cancel()
            await follow.value
            expected=rate == .mb80 ? 524288:8192
            screen.setAnalysisWindow(expected,memory:ring)
            precondition(screen.liveWindowSamples(capacityBytes:1<<20)==min(expected,262144))
        }
        print("Delayed first DMA block: 20 → 50 → 20 MS/s, interval and 65536 → 524288 → 8192 window retention passed")
        let rx=DeskLiveReceiver(a),initial=rx.history.capacity
        rx.editAxes(true)
        rx.presentHistory(LiveRefHistory(capacity:4))
        rx.presentHistory(LiveRefHistory(capacity:5))
        precondition(rx.history.capacity==initial)
        rx.editAxes(false)
        precondition(rx.history.capacity==5)
        let panel=DeskFleetConsole(inventory:{_ in devices},prepare:{plan in
            try DeskRateRun(plan,make:{child in
                let rings=try Dictionary(uniqueKeysWithValues:child.members.map {
                    ($0.id,try RollingMemory(rate:$0.rate,capacityMiB:$0.windowMiB))
                })
                return Burst(child,memories:rings)
            })
        })
        let reader=DeskDiscovery(inventory:{fatalError()},stamp:{[]},check:{fatalError()},connect:{fatalError()})
        let owner=DeskModel(discovery:reader,fleet:panel)
        owner.hardwareCanvas=false
        owner.groupStream=true
        owner.showingLive=true
        await panel.refresh()
        owner.scopeGroup.reconcile(panel)
        let gid=panel.selected.id
        let group=owner.scopeGroup
        let focus=group.focus(panel.selected)
        group.setTriggerRate(125,on:b,plan:panel.selected,console:panel)
        precondition(group.cards(panel.selected).map {$0.io.divider} == [1,125])
        group.setTriggerRate(50,plan:panel.selected,console:panel)
        precondition(group.cards(panel.selected).allSatisfy {$0.io.divider==50})
        group.setStreamRate(.mb20,on:b,plan:panel.selected,console:panel,desk:owner)
        precondition(panel.selected.members.map(\.rate)==[.mb80,.mb20] && group.focus(panel.selected)==focus)
        let mixed=panel.selected.members
        precondition(DeskStreamRate.displayedRate(mixed) == .mb20)
        precondition(DeskStreamRate.displayedRate(Array(mixed.reversed())) == .mb20)
        group.suggest(.mb4,for:a,in:panel.selected)
        precondition(DeskStreamRate.displayedRate(panel.selected.members) == .mb20)
        precondition(DeskStreamRate.displayedRate(mixed.filter {$0.id==a}) == .mb80)
        group.setStreamRate(.mb80,plan:panel.selected,console:panel,desk:owner)
        precondition(panel.selected.members.allSatisfy {$0.rate == .mb80})
        precondition(group.suggestedRate(panel.selected,member:a)==nil)
        panel.start()
        try await FleetDesktopTests.awaitState {
            (panel.running[gid]?.memories[b]?.progress.retained ?? 0)>0 &&
            (panel.running[gid]?.memories[a]?.progress.retained ?? 0)>0
        }
        // DeskLivePanel is recreated on every change of analysis card.
        // Carry the time window and physical channel styles across reader identities.
        let live=DeskScopeCapture(desk:owner,console:panel,scope:group,hardware:false,switchTrigger:{})
        group.inspect(ScopeInput(card:a,channel:0),console:panel)
        let original=live.identity,firstMemory=live.active!
        panel.switchRate(.mb400,in:panel.selected,desk:owner)
        precondition(panel.changingRate[gid]==nil && !firstMemory.stopRequested)
        let screenA=live.makeAnalysis()
        screenA.prepareHistory(.rolling(firstMemory,"A"))
        screenA.livePort=a.port
        _=try await screenA.updateFeed(.rolling(firstMemory,"A"),samples:8192,estimate:true,after:nil)
        live.selectWindow(524288,memory:firstMemory,analysis:screenA)
        group.present(screenA,card:a,rolling:true)
        var zoomed=ScopeViewport(0..<524288)
        zoomed.set(first:393216,count:32768)
        screenA.historyView=zoomed
        let yA=DeskModel.Vertical(gain:2,shift:0.3,baseDivision:12,center:5)
        screenA.vertical[screenA.frame.channels[0]]=yA
        let slow=DeskScopeGroup.liveViewport(zoomed,from:.mb80,to:.mb20,capacity:524288)
        precondition(slow.range==491520..<499712)
        precondition(DeskScopeGroup.liveViewport(slow,from:.mb20,to:.mb80,capacity:524288)==zoomed)
        let pickA=ScopeInput(card:a,channel:0),pickB=ScopeInput(card:b,channel:0)
        group.selectLive(pickB,console:panel)
        let cancelled=(panel.running[gid] as? DeskRateRun)?.focusTask
        group.selectLive(pickA,console:panel)
        await cancelled?.value
        precondition(live.identity==original)
        group.selectLive(pickB,console:panel)
        precondition(live.identity==original)
        await (panel.running[gid] as? DeskRateRun)?.focusTask?.value
        let screenB=live.makeAnalysis(),secondMemory=live.active!
        precondition(screenB.serial>1 && screenB.livePort==b.port && screenB.analysisSamples==524288)
        precondition(screenB.openingPeers?.lines[pickA] != nil && !firstMemory.stopRequested)
        precondition(screenB.horizontalView.range.count==zoomed.range.count)
        precondition(abs(screenB.horizontalView.position-zoomed.position)<0.001)
        group.present(screenB,card:b,rolling:true)
        precondition(screenB.vertical[screenB.frame.channels[0]]==nil)
        let yB=DeskModel.Vertical(gain:0.5,shift:-0.1,baseDivision:7,center:-2)
        screenB.vertical[screenB.frame.channels[0]]=yB
        group.rememberVertical(screenB)
        precondition(group.channelStyles[pickA]?.style==yA && group.channelStyles[pickB]?.style==yB)
        screenA.vertical=[:]
        group.present(screenA,card:a,rolling:true)
        precondition(screenA.vertical[screenA.frame.channels[0]]==yA)
        group.present(screenB,card:b,rolling:true)
        print("Live focus: cancelled stale switch, physical time window and independent input styles passed")
        precondition(live.identity != original && secondMemory !== firstMemory)
        screenB.prepareHistory(.rolling(secondMemory,"B"))
        precondition(screenB.liveWindowSamples(capacityBytes:1<<20)==262144)
        precondition(screenB.liveWindowSamples(capacityBytes:secondMemory.capacity)==524288)
        live.selectWindow(8192,memory:firstMemory,analysis:screenA)
        precondition(live.makeAnalysis().liveWindowSamples(capacityBytes:secondMemory.capacity)==524288)
        live.selectWindow(8192,memory:secondMemory,analysis:screenB)
        group.inspect(ScopeInput(card:a,channel:0),console:panel)
        precondition(live.makeAnalysis().liveWindowSamples(capacityBytes:firstMemory.capacity)==8192)
        if let focus {group.select(focus,console:panel)}
        print("Live analysis: P2 → P3 → P2, preferred points, capacity clamp and stale menu passed")
        owner.startSquare("B")
        for id in [a,b] {
            let other=id==a ? b:a
            let old=panel.running[gid]!.memories
            panel.switchRate(.mb200,on:id,in:panel.selected,desk:owner)
            try await FleetDesktopTests.awaitState {panel.changingRate[gid]==nil}
            precondition(panel.running[gid]?.memories[id] !== old[id])
            precondition(panel.running[gid]?.memories[other] === old[other])
            precondition(panel.selected.members.first(where:{$0.id==id})?.rate == .mb200)
            precondition(owner.squareSources==["B"])
        }
        let prior=panel.running[gid]!.memories
        group.setStreamRate(.mb80,plan:panel.selected,console:panel,desk:owner)
        try await FleetDesktopTests.awaitState {panel.changingRate[gid]==nil}
        precondition(panel.selected.members.allSatisfy {$0.rate == .mb80})
        for id in [a,b] {precondition(panel.running[gid]?.memories[id] !== prior[id])}
        precondition(owner.squareSources==["B"])
        print("Main rates: all channels, per-card overrides, dual rearm and PFI handoff passed")
        panel.switchRate(.mb200,in:panel.selected,desk:owner)
        panel.stopAll()
        try await FleetDesktopTests.awaitState {!panel.busy && owner.squareSources.isEmpty}
        precondition(panel.changingRate.isEmpty)
    }

    private static func squareOwnership()async throws {
        func prepared(_ port:Int,_ overrides:[String:Int]=[:])->Endpoint {
            let fields=["LiveRefProtocol":Int(PXIeLiveRefVersion),"PassivePFIProtocol":1,"PassivePFIAfterRef":1]
            return FleetDesktopTests.device(port,fields:fields.merging(overrides) {_,new in new})
        }
        let devices=Chassis([FleetDesktopTests.F.bridge(),prepared(2),prepared(3),prepared(7)]).fleetDevices().sorted {$0.id.port<$1.id.port}
        precondition(devices.count==3 && devices.allSatisfy {$0.passiveSquare && !$0.passiveTrigger})
        let blocked=Chassis([FleetDesktopTests.F.bridge(),prepared(2,["PassivePFIProtocol":0]),
            prepared(3,["LiveRefReady":1,"LiveRefEpoch":0]),prepared(7,["AnalogBandwidthMHz":175])]).fleetDevices()
        precondition(blocked.count==3 && blocked.allSatisfy {!$0.passiveSquare})
        let a=devices[0].id,b=devices[1].id
        let panel=DeskFleetConsole(inventory:{_ in devices},prepare:{plan in
            let rings=try Dictionary(uniqueKeysWithValues:plan.members.map {
                ($0.id,try RollingMemory(rate:$0.rate,capacityMiB:$0.windowMiB))
            })
            return Burst(plan,memories:rings)
        })
        let reader=DeskDiscovery(inventory:{fatalError()},stamp:{[]},check:{fatalError()},connect:{fatalError()})
        let owner=DeskModel(discovery:reader,fleet:panel)
        owner.hardwareCanvas=true
        await panel.refresh()
        let scope=owner.scopeGroup
        scope.reconcile(panel)
        scope.toggle(devices[2].id,console:panel)
        scope.toggle(b,console:panel)
        precondition(owner.squareNames==["A","B","P7"])
        precondition(owner.canStartSquare("A") && owner.canStartSquare("B") && owner.canStartSquare("P7"))
        let stop=StreamStop()
        try await panel.ownReference(a,stop:stop)
        precondition(!owner.canStartSquare("A") && owner.canStartSquare("B"))
        precondition(!panel.claimSquare(a) && panel.claimSquare(b))
        await panel.endReference(a,stop:stop)
        precondition(owner.canStartSquare("A") && !owner.canStartSquare("B"))
        precondition(panel.claimSquare(a) && panel.squareModules==[a,b])
        precondition(scope.reason(panel) != nil)
        panel.releaseSquare(a)
        precondition(panel.squareModules==[b] && !panel.reserved.contains(a))
        panel.releaseSquare(b)
        owner.hardwareCanvas=false
        owner.groupStream=true
        owner.showingLive=true
        scope.toggle(b,console:panel,rolling:true)
        panel.start()
        try await FleetDesktopTests.awaitState {panel.running[panel.selected.id]?.memories[b]?.progress.retained ?? 0 > 0}
        let live=DeskScopeCapture(desk:owner,console:panel,scope:scope,hardware:false,switchTrigger:{})
        precondition(live.running && !live.canStart && live.blocked==nil)
        owner.startSquare("B")
        precondition(owner.squareSources==["B"] && live.current==a && live.blocked==nil && !live.canStart)
        owner.startSquare("A")
        precondition(owner.squareSources==["A","B"] && panel.squareModules.isEmpty)
        precondition(live.blocked==nil && !live.canStart)
        owner.stopSquare("A")
        precondition(owner.squareSources==["B"] && live.blocked==nil)
        panel.stopAll()
        try await FleetDesktopTests.awaitState {!panel.busy && owner.squareSources.isEmpty}
        precondition(!live.running && live.blocked==nil)
        precondition(panel.claimSquare(b))
        precondition(live.blocked != nil && !live.canStart)
        panel.releaseSquare(b)
        precondition(live.blocked==nil)
        print("PFI: independent slots, hardware exclusion both orders, dual rolling controls and STOP release")
    }

    private static func quickSelection()async throws {
        let devices=rows([2,3]),a=devices[0].id,b=devices[1].id
        let panel=DeskFleetConsole(inventory:{_ in devices},prepare:{Burst($0)})
        await panel.refresh()
        let desk=DeskModel(),scope=desk.scopeGroup
        scope.reconcile(panel)
        let capture=DeskScopeCapture(desk:desk,console:panel,scope:scope,hardware:false,switchTrigger:{})
        precondition(panel.claimSquare(b))
        let route=DeskScopeCapture.route
        precondition(route(panel.selected,b,false) == .unavailable)
        panel.start()
        precondition(!panel.inUse(panel.selected.id))
        scope.toggle(b,console:panel,rolling:true)
        precondition(capture.current==a && route(panel.selected,b,false) == .group)
        precondition(route(panel.selected,nil,false) == .unavailable)
        precondition(route(panel.selected,a,true) == .direct)
        let rebound=FleetBinding(switchID:a.switchID,controller:a.controller,port:a.port,
            registryID:a.registryID,serviceID:994,bdf:a.bdf)
        precondition(route(panel.selected,rebound,false) == .unavailable)
        precondition(!scope.canAdd(b,console:panel,rolling:false))
        precondition(scope.canAdd(b,console:panel,rolling:true))
        panel.start()
        precondition(panel.inUse(panel.selected.id))
        scope.toggle(b,console:panel,rolling:true)
        precondition(panel.selected.members.map { $0.id }==[a])
        try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
        precondition(panel.squareModules==[b] && panel.reserved.contains(b) && panel.frozen?.clips[a] != nil)
        let retained=panel.frozen!.id
        panel.edit {$0.members[0].loadMask=1}
        precondition(panel.frozen?.id==retained && panel.frozen?.plan.members[0].loadMask==nil)
        scope.restoreHighImpedance(ScopeInput(card:a,channel:0),console:panel)
        precondition(panel.frozen?.id==retained && panel.selected.members[0].loadMask==nil)
        scope.toggle(b,console:panel,rolling:true)
        scope.toggle(a,console:panel,rolling:true)
        precondition(capture.current==b && capture.frozenClip==nil && route(panel.selected,b,true) == .direct)
        precondition(route(panel.selected,b,false) == .unavailable)
        panel.releaseSquare(b)
        for pin in [b,a] {
            capture.start()
            try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
            precondition(capture.current==pin && capture.frozenClip != nil && desk.error==nil)
            scope.toggle(pin,console:panel,rolling:true)
            precondition(capture.current==nil && !capture.canStart)
            scope.toggle(pin==b ? a:b,console:panel,rolling:true)
        }
        print("Quick selection: P3 output and P2 Live, direct handoff, busy pins, stale service, P3 → empty → P2")
    }

    private static func recordTriggered()async throws {
        let fs=FileManager.default,root=fs.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try fs.createDirectory(at:root,withIntermediateDirectories:false)
        defer {try? fs.removeItem(at:root)}
        let spool=RecordSpool(),s=RecordWindowTests.settings(4096)
        for start in [0,2] {
            let stream=spool.begin()
            for i in (start+1)...8 {
                let h=try RecordWindowTests.run(s,1...i,capacity:4)
                spool.append(h,after:i-1)
            }
            spool.finish()
            var ids=[Int]()
            for try await batch in stream {
                let copy=try RecordFile.open(batch.save(in:root))
                ids.append(contentsOf:copy.frames.map {Int($0.id)})
            }
            precondition(ids==Array((start+1)...8))
        }
        let peer=FleetBinding(switchID:77,controller:78,port:10,registryID:457,serviceID:274,bdf:"36:0:0")
        let plan=try LiveBusPlan(s,listener:peer)
        var pair=LiveBusHistory(plan)
        let stream=spool.begin()
        let frame=try BusMock.pair(plan,1,after:nil)
        try pair.append(frame,seconds:1)
        spool.append(pair.source,after:0,peer:pair.listener)
        spool.finish()
        var batches=0
        for try await batch in stream {
            let copy=try RecordFile.openGroup(batch.save(in:root))
            precondition(copy.source.latest?.bytes==frame.source.bytes && copy.listener?.latest?.bytes==frame.listener.bytes)
            batches+=1
        }
        precondition(batches==1)
        print("Hardware recording: rollovers, mid-run start, final flush and paired file replay passed")
    }
    private static func recordFromStopped()async throws {
        let devices=rows([2,3])
        let panel=DeskFleetConsole(inventory:{_ in devices},prepare:{plan in
            let rings=try Dictionary(uniqueKeysWithValues:plan.members.map {
                ($0.id,try RollingMemory(rate:$0.rate,capacityMiB:$0.windowMiB))
            })
            return Burst(plan,memories:rings,minimumSamples:65536)
        })
        let reader=DeskDiscovery(inventory:{fatalError()},stamp:{[]},check:{fatalError()},connect:{fatalError()})
        let desk=DeskModel(discovery:reader,fleet:panel)
        desk.hardwareCanvas=false
        desk.groupStream=true
        desk.showingLive=true
        await panel.refresh()
        desk.scopeGroup.reconcile(panel)
        let live=DeskScopeCapture(desk:desk,console:panel,scope:desk.scopeGroup,hardware:false,switchTrigger:{})
        precondition(desk.recordingMode == .timed && desk.recordingDuration==5 && desk.liveRecordingInput==nil)
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:dir)}
        for mode in [DeskModel.RecordingMode.points,.timed,.continuous] {
            desk.recordingMode=mode
            let url=dir.appendingPathComponent(String(describing:mode)+".scope")
            precondition(live.canStart && desk.continuous==nil)
            live.start {
                guard let input=desk.liveRecordingInput else {fatalError("No recording input at start")}
                precondition(input.memory.progress.groups.upperBound==0)
                desk.beginRecording(input,url:url,seconds:mode == .timed ? 0.001:0,
                                    samples:mode == .points ? 8192:nil)
            }
            try await FleetDesktopTests.awaitState {live.active?.progress.retained ?? 0 > 0}
            if mode == .continuous {desk.continuous?.finish()}
            try await FleetDesktopTests.awaitState {desk.continuous==nil}
            precondition(desk.lastContinuous==url && desk.recordWarning==nil && live.running)
            let index=try DeskContinuousFile(url).index
            precondition(index.firstGroup==0 && index.groups>0 && index.complete)
            if mode == .points {precondition(index.groups==4096)}
            live.stop()
            try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
            precondition(desk.recordingMode==mode && live.stoppedHistory != nil)
        }
        print("Stopped Live: timed, continuous and sample count recordings started at group zero")
    }

    private static func softwareEntries()async throws {
        let devices=rows([2,3]),counter=Counter(),desk=DeskModel()
        let panel=DeskFleetConsole(inventory:{_ in devices},prepare:{plan in _=counter.next();return Burst(plan)})
        await panel.refresh()
        let scope=desk.scopeGroup
        scope.reconcile(panel)
        desk.groupStream=true
        desk.showingLive=true
        let live=DeskScopeCapture(desk:desk,console:panel,scope:scope,hardware:false,switchTrigger:{})
        let hardware=DeskScopeCapture(desk:desk,console:panel,scope:scope,hardware:true,switchTrigger:{})
        let initial=panel.selected
        // The button dispatches one request. Redraws, reappearing, group
        // discovery and returning to the same recording do not create one.
        scope.requestLive(panel)
        let request=scope.softwareEntry!
        scope.requestLive(panel)
        precondition(scope.softwareEntry==request && live.running)
        await live.startOnEntry(request)
        try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
        precondition(scope.softwareEntry==nil && counter.value==1 && panel.records.isEmpty && panel.unsaved==0)
        // The first arm replaces the provisional RAM size with the system budget.
        let first=panel.selected
        var expected=initial
        for i in expected.members.indices {
            let member=first.members[i]
            precondition(RollingMemory.sizes.contains(member.windowMiB) && member.windowMiB<=LiveWindowBudget.limit(for:member.id))
            expected.members[i].windowMiB=member.windowMiB
        }
        precondition(first==expected)
        guard let frozen=panel.frozen,let scene=live.scene(segment:0) else {fatalError("Missing stopped page")}
        precondition(frozen.clips.count==2 && scene.traces.count==2 && live.recording==nil)
        precondition(scene.traces.allSatisfy {$0.streaming==nil && $0.frozen != nil && $0.clock.samples<=65536})
        let lines=try await ScopeSampler().read(scene,window:scene.full)
        precondition(lines.count==4 && lines.values.allSatisfy {!$0.bands.isEmpty})
        let history=live.stoppedHistory!
        let range=history.window(samples:4096,secondsBehind:1)
        live.review(range)
        precondition(live.reviewed==range)
        let reviewScene=live.scene(segment:0)!
        precondition(reviewScene.traces.allSatisfy {$0.streaming != nil})
        let reviewed=try await ScopeSampler().read(reviewScene,window:reviewScene.full)
        precondition(reviewed.count==4)
        live.stop()
        live.configure()
        await panel.refresh()
        await live.startOnEntry(request)
        precondition(!live.running && counter.value==1)
        scope.requestLive(panel)
        let canceled=scope.softwareEntry!
        live.stop()
        await live.startOnEntry(canceled)
        precondition(!live.running && counter.value==1)
        desk.hardwareCanvas=true
        scope.requestLive(panel)
        await hardware.startOnEntry(scope.softwareEntry!)
        hardware.configure()
        precondition(!panel.busy && !scope.anyRunning && panel.selected==first && counter.value==1)
        desk.hardwareCanvas=false
        scope.requestLive(panel)
        let old=scope.softwareEntry!
        panel.change(devices[1].id,rate:.mb4)
        await live.startOnEntry(old)
        precondition(!live.running && counter.value==1 && panel.selected != first)
        scope.requestLive(panel)
        await live.startOnEntry(scope.softwareEntry!)
        try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
        precondition(panel.records.isEmpty && counter.value==2 && panel.unsaved==0 && !live.running)
        precondition(panel.totalRecordBytes==0 && panel.frozen != nil && panel.frozen?.id != frozen.id)
        let oldPlan=panel.selected
        scope.suggest(.mb200,for:devices[0].id,in:oldPlan)
        precondition(panel.selected==oldPlan && scope.suggestedRate(oldPlan,member:devices[0].id) == .mb200)
        scope.applyRates(panel)
        precondition(panel.selected.members.map(\.rate)==[.mb200,.mb4])
        scope.choose(.shared,console:panel,rolling:true)
        scope.suggest(.mb20,for:devices[1].id,in:panel.selected)
        scope.applyRates(panel)
        precondition(panel.selected.members.map(\.rate)==[.mb20,.mb20])
        scope.suggest(.mb80,for:devices[1].id,in:panel.selected)
        scope.changeStream(panel.selected.source!,console:panel,rate:.mb4)
        scope.applyRates(panel)
        precondition(panel.selected.members.map(\.rate)==[.mb4,.mb4])
        print("Software entry starts once. Stop, redraw, rescan, changed plans and hardware entry stay idle.")
    }
    private static func ramAndWriter()throws {
        let devices=rows([2,3,7]),ids=devices.map(\.id)
        let a=ids[0],b=ids[1],c=ids[2]
        let plan=FleetPlan(id:UUID(),name:"Three",members:ids.map { .init(id:$0,rate:.mb80,windowMiB:16) },
                           timing:.sharedStart,source:b)
        let rings=try Dictionary(uniqueKeysWithValues:ids.map {($0,try RollingMemory(rate:.mb80,capacityMiB:16))})
        var maxPlan=plan
        for i in maxPlan.members.indices {maxPlan.members[i].windowMiB=32}
        let manager=FleetCoordinator(limit:maxPlan.reservedBytes)
        let claim=try manager.begin(.capture(plan),inventory:devices)
        func rejected(_ work:()throws->Void) {
            do {try work();preconditionFailure("Invalid RAM request was accepted")} catch {}
        }
        rejected {try manager.resize(claim,member:b,rings:rings,size:32)}
        let dir=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:dir,withIntermediateDirectories:true)
        defer {try? FileManager.default.removeItem(at:dir)}
        let url=dir.appendingPathComponent("paired.scope")
        let singleURL=dir.appendingPathComponent("single.scope")
        let writer=try DeskContinuous(memory:rings[a]!,card:"A",url:url,sharedPeer:rings[b]!,physicalPorts:[2,3])
        let solo=try DeskContinuous(memory:rings[c]!,card:"A",url:singleURL,physicalPorts:[7])
        rejected {_=try DeskContinuous(memory:rings[a]!,card:"A",url:url,sharedPeer:rings[a]!,physicalPorts:[2,3])}
        rejected {_=try DeskContinuous(memory:rings[b]!,card:"A",url:url,sharedPeer:rings[a]!,physicalPorts:[3,2])}
        let other=try RollingMemory(rate:.mb4,capacityMiB:16)
        rejected {_=try DeskContinuous(memory:rings[a]!,card:"A",url:url,sharedPeer:other,physicalPorts:[2,3])}
        let samples=16384
        for id in ids {
            let k=Int16(id.port)<<6
            let words=Array(repeating:[k,-k],count:samples).flatMap {$0}
            try rings[id]!.append(words.withUnsafeBytes {Data($0)},tail:Data(),at:0,frames:1,highWater:1,us:10) {true}
        }
        rejected {try manager.resize(claim,member:a,rings:rings,size:32)}
        rejected {try manager.resize(claim,member:b,rings:rings,size:64)}
        precondition(claim.windowPlan==nil && rings.values.allSatisfy {$0.capacity==16<<20})
        try manager.resize(claim,member:b,rings:rings,size:32)
        precondition(claim.windowPlan==maxPlan && maxPlan.sameAcquisition(as:plan))
        precondition(rings.values.allSatisfy {$0.capacity==32<<20 && $0.progress.retained==samples*4})
        writer.finish();solo.finish()
        let info=try writer.run(),single=try solo.run()
        precondition(info.complete && info.physicalPorts==[2,3] && info.groups==UInt64(samples/2))
        precondition(single.displayCards==["P7"] && !single.phaseVerified)
        for (file,ports,expected) in [(url,"2,3",[2.0,-2.0,3.0,-3.0]),(singleURL,"7",[7.0,-7.0])] {
            let data=try DeskContinuousFile(file)
            let page=try data.snapshot(offset:10,samples:128).frame
            precondition(page.metadata.details["physicalPorts"]==ports && page.channels.count==expected.count)
            for (channel,k) in zip(page.channels,expected) {
                precondition(page.values[channel]==Array(repeating:k,count:128))
            }
        }
        // P2 is now a block ahead. The focused frame, trigger input
        // and clip must all exclude the extra data in shared mode.
        let fast=rings[a]!,peers=Array(rings.values)
        let ahead=Data(count:samples*4)
        try fast.append(ahead,tail:Data(),at:UInt64(samples*4),frames:2,highWater:1,us:20) {true}
        let feed=DeskFeed.rolling(fast,"B")
        let common=try feed.snapshot(samples:128,estimate:false,after:nil,port:2,shared:peers)!
        let independent=try feed.snapshot(samples:128,estimate:false,after:nil,port:2)!
        let clip=try feed.capture(samples:128,port:2,shared:peers)
        let signal=try DeskFeed.setupSignal(fast,index:0,scale:nil,shared:peers)
        precondition(common.position==UInt64(samples/2) && independent.position==UInt64(samples))
        precondition(common.frame.metadata.details["physicalPort"]=="2" && clip.frame.values==common.frame.values)
        precondition(signal?.count==samples && signal?.last==2 && common.frame.values != independent.frame.values)
        let extra=try feed.snapshot(samples:128,estimate:false,after:common.position,port:2,shared:peers)
        precondition(extra==nil)
        rejected {_=try feed.capture(samples:samples*2,port:2,shared:peers)}
        try manager.resize(claim,member:b,rings:rings,size:16)
        manager.finish(claim)
        rejected {try manager.resize(claim,member:b,rings:rings,size:32)}
        var local=plan
        local.source=nil;local.timing = .independent
        let individual=try manager.begin(.capture(local),inventory:devices)
        try manager.resize(individual,member:c,rings:rings,size:32)
        precondition(individual.windowPlan?.members.map(\.windowMiB)==[16,16,32])
        precondition(ids.map {rings[$0]!.capacity>>20}==[16,16,32])
        try manager.resize(individual,member:c,rings:rings,size:16)
        manager.finish(individual)
        var packed=local
        packed.members[0].liveInput=1
        var available=devices
        available[0].supportsSingleLive=true
        let singleClaim=try manager.begin(.capture(packed),inventory:available)
        var substituted=rings
        // Same module, capacity and divisor. Refuse a dual or CH 0 ring
        // for a CH 1 reservation before allocating any extra banks.
        rejected {try manager.resize(singleClaim,member:a,rings:substituted,size:32)}
        for ch in 0...1 {
            let memory=try RollingMemory(rate:.mb80,capacityMiB:16,sampledInput:ch)
            try memory.append(Data(count:65536),tail:Data(),at:0,frames:1,highWater:1,us:10) {true}
            substituted[a]=memory
            if ch==0 {
                rejected {try manager.resize(singleClaim,member:a,rings:substituted,size:32)}
                precondition(singleClaim.windowPlan==nil && memory.capacity==16<<20)
            } else {
                try manager.resize(singleClaim,member:a,rings:substituted,size:32)
                precondition(memory.capacity==32<<20 && memory.progress.samples==32768)
            }
        }
        manager.finish(singleClaim)
        let stopping=try manager.begin(.capture(plan),inventory:devices)
        rings[c]!.requestStop()
        rejected {try manager.resize(stopping,member:b,rings:rings,size:32)}
        precondition(stopping.windowPlan==nil && rings.values.allSatisfy {$0.capacity==16<<20})
        manager.finish(stopping)
        print("Fleet RAM resize: three rings, independent, stop, reservation, attribution and shared/single .scope read-back")
    }

    private static func sealedWindow(_ device:FleetDevice)async throws {
        let id=device.id,n=1<<22
        let panel=DeskFleetConsole(inventory:{_ in [device]},prepare:{plan in
            let m=plan.members[0]
            let memory=try RollingMemory(rate:m.rate,capacityMiB:m.windowMiB,sampledInput:m.liveInput)
            return Burst(plan,memories:[id:memory],minimumSamples:n)
        })
        await panel.refresh()
        let scope=DeskScopeGroup()
        scope.reconcile(panel)
        precondition(scope.setStreamInput(0,on:id,console:panel))
        scope.changeStream(id,console:panel,rate:.mb80,window:16)
        let live=DeskScopeCapture(desk:DeskModel(discovery:.live,fleet:panel),console:panel,scope:scope,hardware:false,switchTrigger:{})
        panel.start()
        try await FleetDesktopTests.awaitState {(live.active?.progress.samples ?? 0)>=n}
        let memory=live.active!,screen=live.makeAnalysis(),source=DeskFeed.rolling(memory,"A")
        screen.prepareHistory(source)
        screen.livePort=id.port
        _=try await screen.updateFeed(source,samples:8192,estimate:false,after:nil)
        live.selectWindow(n,memory:memory,analysis:screen)
        panel.displayed(screen.frame,card:id,memory:memory)
        live.stop()
        try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
        precondition(live.frozenWindow===memory && live.frozenClip?.frame.count==8192)
        let frozen=live.makeAnalysis()
        frozen.livePort=id.port
        let reader=DeskFeedReader(source:source,samples:8192,estimate:false,held:false)
        let task=Task {await reader.follow(frozen,wiring:nil) {if let error=$0 {fatalError(error)}}}
        defer {task.cancel()}
        try await FleetDesktopTests.awaitState {frozen.historyTrace?.span==n}
        precondition(frozen.analysisSamples==n && frozen.horizontalView.bounds.count==n)
        let key=ScopeInput(card:id,channel:0)
        let link=ScopeLiveLink(scope:scope,console:panel,rolling:true,running:false,scene:{nil})
        let view=ScopePresentation(link:link,peers:ScopePeers(),ready:true)
        func lane()->Lane {
            let lanes=view.lanes(Lane.make(frozen),desk:frozen)
            precondition(lanes.count==1 && lanes[0].physical==key)
            return lanes[0]
        }
        scope.layout.offset[key] = -0.15
        scope.layout.gain[key]=0.5
        frozen.stacked=false
        precondition(abs(lane().y(0)-0.65)<1e-9)
        frozen.stacked=true
        let centered=lane()
        precondition(centered.y(centered.center)==0.5 && centered.height==1)
        scope.layout[offset:key,solo:true]=0.1
        precondition(abs(lane().y(centered.center)-0.4)<1e-9)
        view.centerSoloTrack(frozen)
        precondition(lane().y(lane().center)==0.5 && scope.layout.gain[key]==0.5)
        frozen.stacked=false
        precondition(abs(lane().y(0)-0.65)<1e-9)
        print("Solo CH0: overlay offset, stacked center, manual position and recenter passed")
        print("Sealed CH0: 4194304 analysis points preserved across STOP with an 8192-point preview")
    }
    private static func singleStreams(_ id:FleetBinding)async throws {
        var row=device(id)
        row.supportsSingleLive=true
        row.supportsOneRecord=true
        try await sealedWindow(row)
        let panel=await console([row]),scope=DeskScopeGroup()
        scope.reconcile(panel)
        precondition(!scope.setStreamInput(2,on:id,console:panel))
        // A channel chosen before checking a board must become its Live
        // default. A later software override remains local to this group.
        scope.toggle(id,console:panel)
        precondition(panel.selected.members.isEmpty)
        precondition(scope.setSampling(OneChannel(1),on:id,console:panel))
        panel.selectAvailable()
        precondition(panel.selected.members.first?.liveInput==1)
        precondition(scope.setStreamInput(0,on:id,console:panel))
        scope.changeStream(id,console:panel,rate:.singleD10,window:64)
        let remembered=panel.selected
        precondition(remembered.members[0].liveInput==0 && scope.receivers[id]?.io.oneChannel?.input==1)
        panel.edit {$0.members=[]}
        panel.create()
        panel.toggle(id)
        precondition(panel.selected.members.first?.liveInput==nil)
        panel.remove()
        scope.toggle(id,console:panel,rolling:true)
        precondition(panel.selected==remembered)
        panel.toggle(id)
        precondition(scope.setSampling(nil,on:id,console:panel))
        panel.toggle(id)
        precondition(panel.selected.members[0].liveInput==nil && panel.selected.members[0].rate == .mb556)
        scope.changeStream(id,console:panel,rate:.mb80,window:32)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at:root,withIntermediateDirectories:false)
        defer {try? FileManager.default.removeItem(at:root)}
        let rates:[RollingRate]=[.mb80,.singleD12,.singleD10,.singleD9,.singleD8]
        let picks=RollingRate.choices(paired:false,version:309,single:true)
        precondition(picks.count==19 && picks.last == .singleD9 && !picks.contains(.singleD8))
        for revision in 0...4 {
            precondition(RollingRate.mb4.admitsSingleReceipt(revision)==(1...3).contains(revision))
            precondition(RollingRate.singleD10.admitsSingleReceipt(revision)==(2...3).contains(revision))
            precondition(RollingRate.singleD9.admitsSingleReceipt(revision)==(revision==3))
        }
        precondition(RollingRate.choices(paired:false,version:309).count==16)
        precondition(RollingRate.choices(paired:true,version:309,single:true).allSatisfy {!$0.singleOnly})
        let pins=rows([2,3]).map(\.id)
        let overloaded=FleetPlan(id:UUID(),name:"Mixed",members:[
            .init(id:pins[0],rate:.mb80,windowMiB:16),
            .init(id:pins[1],rate:.singleD9,windowMiB:16,liveInput:1)])
        guard case let .live(stopped)=try Burst(overloaded,backlogged:pins[1]).acquire() else {fatalError()}
        let freeze=try DeskFleetConsole.Freeze(stopped,display:nil)
        precondition(freeze.live.backlogStops==[pins[1]] && freeze.clips[pins[1]]?.frame.channels==["Pair13D9"])
        precondition(LiveHistoryRange(stopped,card:pins[1])?.choices.last==1048576)
        let analysis=DeskModel()
        for (ch,rate) in [0,1].flatMap({ ch in rates.map {(ch,$0)} }) {
            let key=ScopeInput(card:id,channel:ch)
            if panel.selected.members.first?.liveInput != ch {
                precondition(scope.setSampling(OneChannel(ch),on:id,console:panel))
            }
            precondition(panel.selected.members.first?.liveInput==ch)
            precondition(scope.activeInputs(panel.selected,rolling:true)==[key])
            let member=FleetPlan.Member(id:id,rate:rate,windowMiB:16,liveInput:ch)
            let plan=FleetPlan(id:UUID(),name:"Single",members:[member])
            precondition(plan.liveBytesPerSecond==rate.samplesPerSecond*2)
            precondition(row.supports(plan,member))
            var invalid=plan
            invalid.members[0].liveInput=nil
            if rate.singleOnly {
                precondition((try? invalid.validate())==nil)
                precondition(!row.supports(invalid,invalid.members[0]))
            }
            scope.changeStream(id,console:panel,rate:rate)
            precondition(panel.selected.members.first?.rate==(rate == .singleD8 ? .singleD9:rate))
            let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20)!
            let profile=try FleetProfile(plan) {_ in preset}
            let draft=try profile.draft([row])
            precondition(draft.members[0].liveInput==ch)
            guard case let .live(live)=try Burst(plan).acquire() else {fatalError()}
            let rec=live.tracks[0].recording,memory=rec.memory,p=memory.progress
            let label=ScopeFrame.streamPairLabels(member.rate.divisor)[ch]
            let feed=DeskFeed.rolling(memory,"A")
            func verify(_ frame:ScopeFrame,_ first:Int,_ n:Int) {
                precondition(frame.channels==[label] && frame.metadata.details["sampledInput"]==String(ch))
                precondition(frame.first==first && frame.count==n && frame.intervalS==Double(rate.divisor)/2.5e9,
                             "input \(ch) expected \(first) + \(n), got \(frame.first) + \(frame.count) at \(String(describing:frame.intervalS))")
                let samples=frame.values[label]!
                for j in samples.indices {precondition(samples[j]==Double((first+j)%512-256))}
            }
            precondition(memory.activeInputs==[ch] && p.samples==rec.groups*4 && p.tileSamples==1024)
            let snapshot=try feed.snapshot(samples:65536,estimate:false,after:nil,port:id.port)!
            verify(snapshot.frame,p.samples-65536,65536)
            // Use the same workspace for every transition. CH 1 remains
            // physical input 1 when its only visible trace is at index 0.
            let result=try await analysis.updateFeed(feed,samples:65536,estimate:false,after:nil)
            precondition(result != nil && analysis.triggerChannel==label && analysis.frame.count==65536)
            analysis.trigger = .init(level:-0.5,pretrigger:100,length:512)
            analysis.armed=true
            let aligned=try await analysis.updateFeed(feed,samples:65536,estimate:false,after:nil)
            precondition(aligned?.alignedHits?.matches.isEmpty==false && analysis.triggerChannel==label)
            let csv=root.appendingPathComponent("single.csv")
            let short=try snapshot.frame.slice(0..<64)
            try short.csv().write(to:csv)
            let pageCSV=try ScopeFrame.load(csv,first:7,limit:23,raw:true)
            precondition(pageCSV.channels==[label] && pageCSV.metadata.details["sampledInput"]==String(ch)
                         && pageCSV.metadata.details["samplesPerGroup"]=="4"
                         && pageCSV.first==short.first+7 && pageCSV.intervalS==short.intervalS
                         && pageCSV.metadata.details["streamFirstGroup"]==String((short.first+7)/4)
                         && pageCSV.metadata.details["streamLastGroup"]==String((short.first+29)/4)
                         && pageCSV.values[label]==Array(short.values[label]![7..<30]))
            let estimated=try ScopeFrame(channels:[label],values:[label:short.values[label]!.map {$0*0.125}],
                                         unit:ScopeFrame.estimatedMV,startS:short.startS,intervalS:short.intervalS,
                                         source:short.source,first:short.first,metadata:short.metadata)
            try estimated.csv().write(to:csv)
            let reopened=try ScopeFrame.load(csv)
            precondition(reopened.channels==[label] && reopened.first==short.first && reopened.unit==ScopeFrame.estimatedMV
                         && reopened.metadata.details["sampledInput"]==String(ch) && reopened.values==estimated.values)
            precondition((try? ScopeFrame.load(csv,raw:true))==nil)
            let wrong="nominal_time_s,Pair02D125_signed10-single,Pair13D125_signed10-single\n0,0,0\n5e-8,1,1\n"
            try Data(wrong.utf8).write(to:csv)
            precondition((try? ScopeFrame.load(csv))==nil)
            // Legacy one-column exports at ordinary speeds could be a
            // subset of a dual capture. Only high rates imply packing.
            let oldCSV=String(decoding:short.csv(),as:UTF8.self).replacingOccurrences(of:"-single",with:"")
            try Data(oldCSV.utf8).write(to:csv)
            let oldPage=try ScopeFrame.load(csv,first:7,limit:23,raw:true)
            precondition(oldPage.metadata.details["samplesPerGroup"]==(rate.singleOnly ? "4":"2"))
            for offset in 0...3 {
                let input=DeskFeed.LiveTrigger(channel:label,settings:.init(level:Double(offset)-0.5,pretrigger:2048,length:4096),unit:"code")
                let page=try feed.snapshot(samples:4096,estimate:false,after:nil,trigger:input)!
                precondition(page.alignedHits?.matches.first?.index==2048 && page.frame.first%4==offset)
                verify(page.frame,page.frame.first,4096)
            }
            let clip=try feed.capture(samples:1002)
            verify(clip.frame,p.samples-1002,1002)
            let held=try DeskFleetConsole.Freeze(live,display:nil)
            verify(held.clips[id]!.frame,p.samples-65536,65536)
            let history=LiveHistoryRange(live,card:id)!
            precondition(history.count==p.samples)
            let range=history.window(samples:8192,secondsBehind:0.003)
            let page=try history.feed(range).snapshot(samples:range.count,estimate:false,after:nil)!
            verify(page.frame,range.lowerBound,8192)
            let view=history.overview(7..<1007)!
            precondition(view.columns.count==1000 && view.firstSample==7)
            precondition((ch==0 ? view.columns[0].lo0:view.columns[0].lo1) == -249)
            var stale=member
            stale.rate = .mb20
            let trace=ScopeTrace.stream(stale,memory,p)
            precondition(trace.clock.stepNS==1e9/rate.samplesPerSecond && trace.inputs==[ch] && trace.lanes[ch]==label)
            let scene=ScopeScene(traces:[trace],timing:"test")
            let lines=try await ScopeSampler().read(scene,window:.init(lower:trace.clock.time(p.samples-3332),upper:0))
            precondition(lines.count==1 && lines[key]?.bands.last?.high==255)
            let folder=root.appendingPathComponent("P\(ch)-\(rate.rawValue).pxlive")
            let manifest=try rec.export(folder)
            precondition(manifest.channels==[label] && manifest.shape==[p.samples,1])
            let replay=try SD200LiveRecording.open(folder)
            verify(try replay.frame(start:1,count:33),4,132)
            let group=root.appendingPathComponent("Single\(ch)-\(rate.rawValue).pxgroup")
            try live.export(group)
            let restored=try SD200LiveRecording.openGroup(group)
            verify(try restored.tracks[0].recording.frame(start:3,count:25),12,100)
            let url=root.appendingPathComponent("Live\(ch)-\(rate.rawValue).scope")
            let saved=try DeskContinuous(recording:rec,url:url).run()
            precondition(saved.sampledInput==ch && saved.columns==[label])
            let file=try DeskContinuousFile(url)
            verify(try file.snapshot(offset:7,samples:2002).frame,28,2002)
            if rate == .mb80 {
                let viewer=replayDesk(panel)
                viewer.hardwareCanvas=true
                viewer.openAcquisitionRecordings([root.appendingPathComponent("bad.pxlive")])
                try await FleetDesktopTests.awaitState {!viewer.busy}
                precondition(viewer.error != nil && viewer.hardwareCanvas && !viewer.showingLive)
                viewer.error=nil
                viewer.openAcquisitionRecordings([ch==0 ? folder:folder.appendingPathComponent("index.json")])
                try await FleetDesktopTests.awaitState {!viewer.busy}
                precondition(viewer.showingLive && !viewer.hardwareCanvas && viewer.liveRecording?.replay==true)
                precondition(viewer.liveActive==nil && viewer.liveSaved?.path==folder.path)
                viewer.openAcquisitionRecordings([url])
                precondition(!viewer.showingLive && viewer.playback?.url==url)
                viewer.openAcquisitionRecordings([root.appendingPathComponent("missing.pxduo")])
                try await FleetDesktopTests.awaitState {!viewer.busy}
                precondition(viewer.error != nil && viewer.playback?.url==url)
            }
            let array=root.appendingPathComponent("Live\(ch)-\(rate.rawValue).npy")
            try file.export(to:array,numpy:true)
            let expected=try Data(contentsOf:folder.appendingPathComponent(manifest.file))
            let exported=try Data(contentsOf:array)
            precondition(expected==exported)
        }
        precondition(scope.setSampling(nil,on:id,console:panel))
        precondition(panel.selected.members.first?.liveInput==nil)
        precondition(panel.selected.members.first?.rate == .mb556)
        print("Single-input Live: 20, 208.33, 250, 277.78 and 312.5 MS/s, both physical channels, trigger phases 0...3, frozen history, RAM, group and .scope round trips passed")
    }

    /// Reproduce the shared-start display race with two independent RAM
    /// writers. Observe the actual publication, before any view task can run.
    private static func sharedLivePages()async throws {
        let ids=rows([2,3]).map(\.id)
        let members=ids.map {FleetPlan.Member(id:$0,rate:.mb80,windowMiB:2)}
        let rings=try members.map {try RollingMemory(rate:$0.rate,capacityMiB:$0.windowMiB)}
        let n=65536
        func write(_ card:Int,_ sequence:Int)throws {
            let k=Int16(sequence+100*card)<<6
            var raw=Data(count:n*4)
            raw.withUnsafeMutableBytes {buf in
                let words=buf.bindMemory(to:Int16.self)
                for j in 0..<n {words[2*j]=k;words[2*j+1] = -k}
            }
            try rings[card].append(raw,tail:Data(),at:UInt64((sequence-1)*raw.count),
                                   frames:sequence,highWater:1,us:UInt64(sequence)) {true}
        }
        let group=DeskFeed.Group(memories:rings,members:members,focus:ids[0])
        let feed=DeskFeed.rolling(rings[0],"A")
        let desk=DeskModel()
        desk.prepareHistory(feed)
        var previous=ScopePeers(),published=0
        let watch=desk.$page.dropFirst().sink {page in
            let shown=page.displayPeers(previous,shared:true)
            guard let grid=shown.grid,let end=shown.common?.endSample else {fatalError("Solo page in a shared run")}
            let sequence=Int(end)/n
            precondition(shown.frame==page.id && shown.lines.count==2 && !shown.timing.isEmpty)
            precondition(grid.stepNS==50 && grid.display.upper==0 && grid.display.lower == -Double(n-1)*50)
            precondition(page.frame.first==Int(end)-n && page.frame.values[page.frame.channels[0]]?.last==Double(sequence))
            for i in 0...1 {
                let key=ScopeInput(card:ids[1],channel:i)
                let expected=Double(100+sequence)*(i==0 ? 1:-1)
                guard let line=shown.lines[key] else {fatalError("Missing P3 input")}
                precondition(line.read(0)?.high==expected && line.read(grid.firstNS)?.low==expected)
                precondition(shown.stats[key]?.mean==expected && shown.stats[key]?.count==n)
            }
            previous=shown
            published+=1
        }
        try write(0,1)
        let early=try await desk.updateFeed(feed,samples:n,estimate:false,after:nil,group:group)
        precondition(early==nil && published==0)
        try write(1,1)
        try write(0,2)
        let first=try await desk.updateFeed(feed,samples:n,estimate:false,after:nil,group:group)
        precondition(first?.common?.endSample==UInt64(n) && published==1)
        let initial=desk.page
        desk.setAnalysisWindow(n,memory:rings[0])
        for sequence in 2...14 {
            try write(1,sequence)
            try write(0,sequence+1)
            let prior=desk.page.id
            // DMA has priority. An unavailable listener skips the redraw
            // without changing either the page or the history counters.
            rings[1].beginHistoryWrite()
            rings[1].beginHistoryWrite()
            await desk.refreshHistory(rings[0],group:group)
            rings[1].endHistoryWrite()
            rings[1].endHistoryWrite()
            precondition(desk.page.id==prior && desk.liveGrid?.page==prior && published==sequence-1)
            await desk.refreshHistory(rings[0],group:group)
            precondition(desk.page.id != prior && desk.liveGrid?.page==desk.page.id && published==sequence)
        }
        watch.cancel()
        // The initial page is long gone from both rings. Keep its original
        // readout, reject a late re-render and never borrow a newer peer.
        let stale=initial.displayPeers(previous,shared:true)
        precondition(stale.frame==initial.id && stale.stats[ScopeInput(card:ids[1],channel:0)]?.mean==101)
        let expired=await group.preview(initial,common:first!.common!,range:0..<n,gate:0..<n)
        precondition(expired==nil)
        let other=DeskFeed.Group(memories:rings,members:members,focus:ids[1])
        let reversed=DeskModel()
        let otherFeed=DeskFeed.rolling(rings[1],"B")
        _=try await reversed.updateFeed(otherFeed,samples:n,estimate:false,after:nil,group:other)
        precondition(reversed.page.sharedPeers?.stats[ScopeInput(card:ids[0],channel:0)]?.mean==14)
        precondition(reversed.frame.values[reversed.frame.channels[0]]?.first==114)
        let replacement=try RollingMemory(rate:.mb80,capacityMiB:2)
        let next=DeskFeed.Group(memories:[rings[0],replacement],members:members,focus:ids[0])
        let reader=DeskFeedReader(source:feed,samples:n,estimate:false,held:false,group:group)
        var updated=reader
        updated.group=next
        precondition(updated.query != reader.query && !next.matches(rings[1]))
        let solo=DeskModel()
        _=try await solo.updateFeed(feed,samples:n,estimate:false,after:nil)
        precondition(solo.page.sharedPeers==nil && solo.frame.values[solo.frame.channels[0]]?.first==15)
        let heldPage=desk.page.id
        let hold=DeskFeedReader(source:feed,samples:n,estimate:false,held:true,group:group)
        try write(1,15)
        await hold.follow(desk,wiring:nil) {_ in preconditionFailure("Held reader advanced")}
        precondition(desk.page.id==heldPage)
        let follow=Task {await reader.follow(desk,wiring:nil) {if let issue=$0 {fatalError(issue)}}}
        defer {follow.cancel()}
        try await FleetDesktopTests.awaitState {desk.page.id != heldPage}
        follow.cancel()
        await follow.value
        precondition(desk.analysisSamples==n && desk.page.sharedPeers?.common?.endSample==UInt64(n*15))
        precondition(desk.page.sharedPeers?.stats[ScopeInput(card:ids[1],channel:1)]?.mean == -115)
        print("Shared Live: 14 coherent P2/P3 pages at 20 MS/s, writer contention, wrap, stale jobs, focus reversal, ring replacement and hold/resume")
    }

    private static func sharedLiveLevels()async throws {
        let devices=rows([2,3]),panel=await console(devices),scope=DeskScopeGroup()
        let a=devices[0].id,b=devices[1].id,n=65536
        scope.reconcile(panel)
        scope.changeStream(a,console:panel,rate:.mb80,window:16)
        scope.choose(.shared,console:panel,rolling:true)
        let link=ScopeLiveLink(scope:scope,console:panel,rolling:true,running:true,scene:{nil})
        precondition(link.focus==a && link.inputs.count==4)
        let desk=DeskModel(),key=ScopeInput(card:b,channel:0)
        let source=try RollingMemory(rate:.mb80,capacityMiB:16)
        var listener=try RollingMemory(rate:.mb80,capacityMiB:16)
        let feed=DeskFeed.rolling(source,"A")
        desk.prepareHistory(feed)
        var seq=0
        func push(_ low:Int16,_ high:Int16)async throws->Lane {
            // Both cards see the same two rails. The outer extrema move
            // across a 6/8 units-per-division boundary on successive pages.
            var data=Data(count:4*n)
            data.withUnsafeMutableBytes {buf in
                let words=buf.bindMemory(to:Int16.self)
                for i in 0..<n {
                    words[2*i]=(i%2==0 ? low:high)<<6
                    words[2*i+1]=0
                }
            }
            seq+=1
            for ring in [source,listener] {
                try ring.append(data,tail:Data(),at:UInt64(data.count*(seq-1)),frames:seq,highWater:1,us:UInt64(seq)) {true}
            }
            let group=DeskFeed.Group(memories:[source,listener],members:panel.selected.ordered,focus:a)
            let next=try await desk.updateFeed(feed,samples:n,estimate:false,after:nil,group:group)
            guard let peers=desk.page.sharedPeers,let line=peers.lines[key] else {fatalError("Missing shared levels")}
            precondition(next?.common?.endSample==UInt64(seq*n))
            precondition(line.limits==Double(low)...Double(high))
            precondition(peers.stats[key]?.mean==(Double(low)+Double(high))/2)
            let view=ScopePresentation(link:link,peers:peers,ready:true)
            return view.lanes(Lane.make(desk),desk:desk).first {$0.physical==key}!
        }
        let first=try await push(-5,5)
        precondition(first.center==0 && first.division==6)
        for bounds:(Int16,Int16) in [(-5,6),(-6,5),(-4,5),(-5,6)] {
            let now=try await push(bounds.0,bounds.1)
            precondition(now.center==first.center && now.division==first.division)
        }
        let jump=try await push(-5,35)
        precondition(jump.center==15 && jump.division>first.division)
        // Soloing a remote trace must center its two rails without
        // modifying the previously arranged multi-track layout.
        scope.layout.offset[key] = -0.15
        scope.layout.solo(key,among:link.inputs)
        let solo=try await push(-5,35)
        precondition(abs((solo.y(-5)+solo.y(35))/2-0.5)<1e-9)
        scope.layout.hidden.removeAll()
        let restored=try await push(-5,35)
        precondition(abs(restored.shift+0.3)<1e-9)
        scope.layout.offset[key]=nil
        desk.resetVertical(key.short)
        let reset=try await push(-5,5)
        precondition(reset.center==0 && reset.division==first.division)
        _=try await push(-5,35)
        let replacement=try RollingMemory(rate:.mb80,capacityMiB:16)
        // Replace only the listener, with the same endpoint and progress.
        try replacement.append(Data(count:4*n*seq),tail:Data(),at:0,frames:seq,highWater:1,us:UInt64(seq)) {true}
        listener=replacement
        let fresh=try await push(-5,5)
        precondition(fresh.center==0 && fresh.division==first.division)
        print("Shared Live: noise at a division boundary, raw extrema and means, large step, vertical reset and listener replacement passed")
    }

    private static func sharedLiveGates()async throws {
        // The viewport and cursor gate have different half-open bounds.
        // Neither starts on a tile. D36 has a fractional sample period.
        let rate=RollingRate.mb278,ids=rows([3,7,2]).map(\.id)
        let members=ids.map {FleetPlan.Member(id:$0,rate:rate,windowMiB:16)}
        let rings=try members.map {try RollingMemory(rate:$0.rate,capacityMiB:$0.windowMiB)}
        let n=65536
        var words=[Int16](repeating:0,count:2*n)
        for i in 0..<n {words[i*2]=Int16(i%251)<<6;words[i*2+1] = -words[i*2]}
        let bytes=words.withUnsafeBytes {Data($0)}
        for ring in rings {try ring.append(bytes,tail:Data(),at:0,frames:1,highWater:1,us:1) {true}}
        let group=DeskFeed.Group(memories:rings,members:members,focus:ids[1])
        let feed=DeskFeed.rolling(rings[1],"A")
        let step=try feed.snapshot(samples:n,estimate:false,after:nil,shared:rings)!
        let page=try DeskPage(step.frame)
        let gate=17..<301,view=91..<501
        guard let peers=await group.preview(page,common:step.common!,range:view,gate:gate) else {
            fatalError("Shared D36 preview was lost")
        }
        precondition(peers.lines.count==4 && peers.stats.count==4)
        for (key,line) in peers.lines {
            precondition(key.card != ids[1] && line.bands.count==view.count)
            precondition(line.bands.first?.first==view.lowerBound && line.bands.last?.last==view.upperBound-1)
            let samples=gate.map {Double(words[$0*2+key.channel]>>6)}
            let stats=peers.stats[key]!
            precondition(stats.count==samples.count && abs(stats.mean-samples.reduce(0,+)/Double(samples.count))<1e-8)
        }
        print("Shared Live: three modules, D36, interior zoom, cursor gate and exact native extrema passed")
    }

    private static func largeLiveGates()async throws {
        let members=rows([2,3]).map {FleetPlan.Member(id:$0.id,rate:.mb80,windowMiB:16)}
        let n=1<<21,sampler=ScopeSampler()
        var traces=[ScopeTrace]()
        for (card,member) in members.enumerated() {
            let ring=try RollingMemory(rate:.mb80,capacityMiB:16)
            var data=Data(count:4*n)
            data.withUnsafeMutableBytes {raw in
                let x=raw.bindMemory(to:Int16.self)
                for i in 0..<n {
                    x[2*i]=Int16(card+1)<<6
                    x[2*i+1] = -x[2*i]
                }
                x[2*(n-3)]=127<<6
            }
            try ring.append(data,tail:Data(),at:0,frames:1,highWater:1,us:1) {true}
            traces.append(.stream(member,ring,ring.progress))
        }
        for (card,trace) in traces.enumerated() {
            let scene=ScopeScene(traces:[trace],timing:"peer")
            for count in [524288,1048576,n-1,n] {
                let gate=ScopeSpan(lower:trace.clock.time(n-count),upper:trace.clock.time(n))
                let stats=try await sampler.metrics(scene,gate:gate)
                let a=stats[ScopeInput(card:trace.card,channel:0)]!
                let b=stats[ScopeInput(card:trace.card,channel:1)]!
                let v=Double(card+1)
                precondition(a.count==count && a.maximum==127 && a.minimum==v)
                precondition(abs(a.mean-(v+(127-v)/Double(count)))<1e-9)
                precondition(b.count==count && b.mean == -v && b.rms==v)
            }
        }
        print("Live P2/P3: both focus directions, 524288 and 1048576 native points, odd tail and deep extrema passed")
    }

    private static func rollingBands(_ id:FleetBinding)async throws {
        let member=FleetPlan.Member(id:id,rate:.mb80,windowMiB:2)
        let memory=try RollingMemory(rate:member.rate,capacityMiB:member.windowMiB)
        let n=memory.capacity/4,advance=32768
        var words=[Int16](repeating:0,count:2*n)
        for i in 0..<n {
            let ramp=Int16(i%8192/16-256)
            words[2*i]=ramp<<6
            words[2*i+1] = -ramp<<6
        }
        words[2*n-2]=511<<6
        words[0] = -512<<6
        words[2*advance-1] = -511<<6
        let raw=words.withUnsafeBytes {Data($0)}
        try memory.append(raw,tail:Data(),at:0,frames:1,highWater:1,us:1) {true}
        let stale=ScopeTrace.stream(member,memory,memory.progress)
        let replacement=try RollingMemory(rate:member.rate,capacityMiB:member.windowMiB)
        try replacement.append(raw,tail:Data(),at:0,frames:1,highWater:1,us:1) {true}
        precondition(stale.stamp != ScopeTrace.stream(member,replacement,replacement.progress).stamp)
        try memory.append(raw.prefix(advance*4),tail:Data(),at:UInt64(raw.count),frames:2,highWater:1,us:2) {true}
        let sampler=ScopeSampler(),trace=ScopeTrace.stream(member,memory,memory.progress)
        let scene=ScopeScene(traces:[trace],timing:"test")
        precondition(trace.clock.samples==n)
        for count in [64,127,4095,4096,4097,8193,65537,262146,n] {
            let window=ScopeSpan(lower:trace.clock.time(n-count+1),upper:0)
            let result=try await sampler.read(scene,window:window)
            precondition(result.count==2)
            for channel in 0...1 {
                let key=ScopeInput(card:id,channel:channel)
                guard let line=result[key] else {fatalError("Missing rolling input")}
                precondition(line.points==(count<=4096))
                precondition(!line.bands.isEmpty && line.bands.count<=4096)
                if count==65537 {precondition(line.bands.count>3800)}
                var next=n-count
                for band in line.bands {
                    precondition(band.first==next && band.last<n)
                    var lo=512,hi = -513
                    for j in band.first...band.last {
                        let value=Int(words[2*((j+advance)%n)+channel]>>6)
                        lo=min(lo,value);hi=max(hi,value)
                    }
                    precondition(band.low==Double(lo) && band.high==Double(hi))
                    next=band.last+1
                }
                precondition(next==n && line.read(0)?.last==n-1)
            }
        }
        let prior=ScopeBand(first:0,last:15,low:2,high:4)
        let step=ScopeBand(first:16,last:31,low:7,high:10).bridge(from:prior)
        precondition(step?.start==4 && step?.end==7)
        precondition(ScopeBand(first:17,last:31,low:7,high:10).bridge(from:prior)==nil)
        precondition(ScopeBand(first:16,last:31,low:3,high:10).bridge(from:prior)==nil)
        do {
            let old=ScopeScene(traces:[stale],timing:"test")
            _=try await sampler.read(old,window:.init(lower:stale.clock.time(0),upper:stale.clock.time(2048)))
            fatalError("Reused a range evicted by wrap")
        } catch {}
        print("Rolling peers: 9 windows, odd ends, wrap, pulse extrema, step boundaries, gaps and stale reads")
    }

    private static func frozenTriggers()async throws {
        let list=rows([2]),card=list[0].id
        let panel=DeskFleetConsole(inventory:{_ in list},prepare:{Burst($0)})
        await panel.refresh()
        let scope=DeskScopeGroup()
        scope.reconcile(panel)
        let link=ScopeLiveLink(scope:scope,console:panel,rolling:true,running:false,scene:{nil})
        for rate in [RollingRate.mb556,.mb200] {
            panel.change(card,rate:rate,window:16)
            panel.start()
            try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
            guard let clip=panel.frozen?.clips[card] else {fatalError(panel.groupIssues.description)}
            for i in 0...1 {
                let key=ScopeInput(card:card,channel:i)
                scope.inspect(key,console:panel)
                var setup=DeskScopeGroup.SoftwareSetup()
                setup.armed=true
                setup.settings.holdoff=15000
                scope.software[key]=setup
                let analysis=DeskModel()
                link.applySelection(analysis,force:true)
                link.restoreSoftware(analysis)
                let reader=DeskFeedReader(source:.clip(clip),samples:8192,estimate:false,held:false)
                var failure:String?
                await reader.follow(analysis,wiring:nil) {failure=$0}
                guard analysis.serial>1 else {fatalError(failure ?? "Frozen trigger page missing")}
                link.applySelection(analysis,force:true)
                link.restoreSoftware(analysis)
                let name=ScopeFrame.streamPairLabels(rate.divisor)[i]
                precondition(failure==nil && analysis.armed && analysis.triggerChannel==name)
                precondition(analysis.trigger==setup.settings && analysis.frame.values==clip.frame.values)
                precondition(analysis.page.metrics[name] != nil && panel.records.isEmpty && panel.unsaved==0)
            }
        }
        print("Frozen software trigger: both inputs at divisors 18 and 50, exact frame and trigger restored")
    }

    private static func stoppedFrames()async throws {
        let panel=try await recordedPanel()
        let ids=panel.records.map(\.id),size=panel.totalRecordBytes
        let member=panel.selected.members[0].id
        var page:UUID?
        weak var previous:RollingMemory?
        for n in 0..<5 {
            panel.start()
            precondition(previous==nil)
            try await FleetDesktopTests.awaitState {panel.running[panel.selected.id] != nil}
            let current={ [weak ring=panel.running[panel.selected.id]?.memories[member]] in ring }
            precondition(current() != nil && panel.frozen==nil && panel.keeping.isEmpty)
            try await FleetDesktopTests.awaitState {(current()?.progress.retained ?? 0)>0}
            // A held page need not be the newest DMA block. Keep that exact
            // interval, including when its first sample is odd.
            let raw=try current()!.read(2..<2051)
            let frame=try DeskFeed.decode([raw],card:"A",first:2,divisor:current()!.rate.divisor,
                paired:true,scales:nil,estimate:false,position:2051,live:true,skipSample:true,physicalPorts:[member.port]).frame
            panel.displayed(frame,card:member,memory:current()!)
            if n.isMultiple(of:2) {panel.stopAll()} else {panel.stop(panel.selected.id)}
            try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
            guard let frozen=panel.frozen,let clip=frozen.clips[member] else {fatalError("Missing frozen input")}
            guard let history=LiveHistoryRange(frozen.live,card:member) else {fatalError("Missing sealed history")}
            precondition(history.recording.memory===current())
            previous=current()
            let whole=history.overview(0..<history.count)!
            precondition(whole.endSample-whole.firstSample==history.count && !whole.columns.isEmpty)
            let detail=history.overview(7..<1007)!
            precondition(detail.columns.count==1000 && detail.firstSample==whole.firstSample+7)
            for behind in [Double(history.count)/history.rate,Double(history.count)/2/history.rate,0] {
                let range=history.window(samples:4096,secondsBehind:behind)
                precondition(range.count==4096 && range.lowerBound>=0 && range.upperBound<=history.count)
                precondition(history.window(samples:4096,secondsBehind:history.secondsBehind(range))==range)
                let model=DeskModel()
                model.livePort=member.port
                var reader=DeskFeedReader(source:history.feed(range),samples:8192,estimate:false,held:false)
                reader.selectedSamples=range.count
                await reader.follow(model,wiring:nil) {if let error=$0 {fatalError(error)}}
                precondition(model.frame.first==range.lowerBound && model.frame.count==range.count)
                let expected=try history.recording.frame(start:range.lowerBound/2,count:range.count/2)
                precondition(model.frame.values==expected.values)
            }
            precondition(clip.frame.first==5 && clip.frame.values==frame.values && frozen.id != page)
            precondition(panel.records.map(\.id)==ids && panel.totalRecordBytes==size && panel.unsaved==2)
            precondition(panel.displayedRecording==nil && panel.keeping.isEmpty)
            page=frozen.id
        }
        print("Live STOP: 5 rings replaced, retained history with first/middle/last analysis windows, two explicit recordings unchanged")
    }

    private static func replayDesk(_ panel:DeskFleetConsole) -> DeskModel {
        let feed=DeskDiscovery(inventory:{fatalError("Unexpected PCI access during replay")},
                               stamp:{[]},check:{},connect:{fatalError("Unexpected connection")})
        return DeskModel(discovery:feed,fleet:panel)
    }

    private static func recordingSelection()async throws {
        let panel=try await recordedPanel()
        let a=panel.records[0],b=panel.records[1]
        precondition(a.capture.plan==b.capture.plan && a.capture.bytes==b.capture.bytes)
        precondition(a.id != b.id && a.title != b.title && panel.unsaved==2)
        let total=UInt64(4*RollingRate.mb80.block)
        precondition(panel.totalRecordBytes==total && panel.totalRecordBytes==2*a.capture.bytes)
        precondition(panel.recordingSummary.contains(String(format:"%.1f MiB",Double(total)/1048576)))
        panel.shown=a.id
        precondition(panel.displayedRecording?.id==a.id)
        let owner=replayDesk(panel),scope=owner.scopeGroup
        scope.reconcile(panel)
        let source=DeskScopeCapture(desk:owner,console:panel,scope:scope,hardware:false,switchTrigger:{})
        source.rememberHistory(0.375)
        scope.inspect(.init(card:panel.selected.members[1].id,channel:0),console:panel)
        precondition(abs(source.historySelection-0.375)<1e-10)
        panel.shown=b.id
        precondition(source.historySelection==1)
        panel.shown=a.id
        let member=panel.selected.members[0].id
        panel.toggle(member)
        precondition(panel.displayedRecording==nil && panel.unsaved==2)
        panel.edit {$0=a.capture.plan}
        precondition(panel.displayedRecording?.id==a.id)
        let target=FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString+".pxgroup",isDirectory:true)
        defer {try? FileManager.default.removeItem(at:target)}
        panel.save(a,to:target)
        panel.release(a)
        precondition(panel.records.count==2 && panel.unsaved==2)
        try await FleetDesktopTests.awaitState {!panel.busy}
        precondition(panel.unsaved==1 && panel.displayedRecording?.saved==target,panel.notice ?? "Save failed")
        panel.release(a)
        precondition(panel.displayedRecording?.number==2 && panel.totalRecordBytes==b.capture.bytes)
        owner.hardwareCanvas=true
        owner.openAcquisitionRecordings([])
        precondition(owner.hardwareCanvas && !owner.showingFleet && panel.records.count==1)
        owner.openAcquisitionRecordings([target,target.appendingPathComponent("other.pxfast")])
        precondition(owner.error != nil && !panel.opening && owner.hardwareCanvas)
        owner.error=nil
        owner.openAcquisitionRecordings([target.appendingPathComponent("missing.pxgroup")])
        precondition(!owner.canOpenAcquisitionRecording)
        try await FleetDesktopTests.awaitState {!panel.busy}
        precondition(owner.error != nil && !owner.showingFleet && owner.hardwareCanvas && panel.records.count==1)
        owner.error=nil
        owner.openAcquisitionRecordings([target.appendingPathComponent("index.json")])
        try await FleetDesktopTests.awaitState {!panel.busy}
        precondition(owner.showingFleet && owner.fleetPage == .recordings && owner.error==nil)
        precondition(panel.displayedRecording?.number==3 && panel.recording?.saved==target,panel.notice ?? "Reopen failed")
        precondition(panel.unsaved==1 && panel.totalRecordBytes==2*b.capture.bytes)
        panel.release(b)
        precondition(panel.unsaved==0 && panel.records.first?.number==3)
        print("Group recordings: equal-size duplicates, selection, exact setup, save, release and reopen passed")
    }

    private static func stackedHistory() async throws {
        let desk=DeskModel(),trigger=DeepViewTests.points/2
        let record=try DeepViewTests.record(trigger,ordinal:1)
        desk.stacked=true
        _=try await desk.refreshDeep(record,corrected:false)
        let overview=desk.liveLevels
        for start in [trigger+40,trigger+490,trigger+600,trigger-10,trigger+40] {
            var view=desk.horizontalView
            view.set(first:start,count:80)
            desk.moveHorizontal(view,panning:false)
            _=try await desk.refreshDeep(record,corrected:false)
            let lanes=Lane.make(desk)
            precondition(lanes.count==2 && desk.liveLevels==overview)
            for lane in lanes {
                let m=desk.page.metrics[lane.name]!
                precondition(lane.center==(m.minimum+m.maximum)/2)
                precondition(abs(lane.y(m.minimum)+lane.y(m.maximum)-2*lane.position)<1e-9)
            }
            if start==trigger+490 || start==trigger-10 {
                precondition(lanes[0].center==0 && lanes[0].division==60)
            } else {precondition(abs(lanes[0].center)==100)}
        }
        desk.resetTime()
        _=try await desk.refreshDeep(record,corrected:false)
        precondition(Lane.make(desk)[0].center==0)
        print("Stacked hardware history: high, falling, low, rising, return and whole record centered")
    }

    private static func triggerReposition() async throws {
        let desk=DeskModel(),n=262144
        let window=RecordWindow(samples:n)
        let first=try DeepViewTests.record(DeepViewTests.points/2,ordinal:1,divider:20)
        _=try await desk.refreshDeep(first,window:window,corrected:false,livePosition:500)
        var zoom=desk.horizontalView
        zoom.set(first:32768,count:214872)
        desk.moveHorizontal(zoom,panning:false)
        _=try await desk.refreshDeep(first,window:window,corrected:false,livePosition:500)
        let expected=desk.hardwareTriggerFraction(0.625)
        precondition(abs(expected-desk.hardwareTriggerFraction(0.5)-0.125*Double(n)/Double(zoom.range.count-1))<0.001)
        let next=try DeepViewTests.record(DeepViewTests.points*5/8,ordinal:2,divider:20,at:625)
        _=try await desk.refreshDeep(next,window:window,corrected:false,livePosition:625)
        precondition(desk.horizontalView==zoom && abs(desk.hardwareTriggerFraction(0.625)-expected)<0.002)
        print("Live T drag: local window and zoom retained after rearm")
    }

    private static func triggerMotion() {
        var writes=[Int]()
        let axes=HardwareTriggerAxes(channel:"CH0",steps:16,limits:-160...160,position:500,
            place:{Double($0)/1000},setSteps:{writes.append($0)},setPosition:{writes.append($0)})
        let level=TriggerHandleMotion(origin:160,value:40,unitsPerPoint:-0.5,bounds:-400...400)
        let time=TriggerHandleMotion(origin:400,value:0.5,unitsPerPoint:1.0/80000,bounds:0...1)
        for i in -400...400 {
            let dx=Double(i)/4
            let v=level.sample(dx),t=time.sample(dx)
            precondition(abs(v.pixel-160-dx)<1e-8 && abs(t.pixel-400-dx)<1e-8)
            precondition(axes.step(at:v.setting)==Int(((40-dx/2)/2.5).rounded()))
            precondition(abs(Double(axes.position(at:t.setting))-t.setting*1000)<=0.500001)
        }
        precondition(level.sample(-2000).setting==400 && time.sample(-100000).setting==0)
        precondition(level.sample(2000).setting == -400 && time.sample(100000).setting==1)
        precondition(time.sample(.nan).pixel==400 && level.sample(0).pixel==160 && writes.isEmpty)
        print("Trigger handles: continuous subpixel motion, voltage limits and zoomed positions passed")
    }
    private static func trackpadPinch() {
        var pinch=TrackpadTimePinch()
        var view=ScopeViewport(0..<(1<<27))
        view.set(first:50000000,count:1918704)
        let anchor=view.index(at:0.37)
        var widths=Set<Int>()
        func apply(_ delta:Double,_ begin:Bool=false,_ end:Bool=false) {
            let prior=view
            if let next=pinch.update(prior,delta:delta,began:begin,ended:end,origin:{
                TimeZoomMotion(origin:prior,anchor:begin ? 0.37:0.95,triggerAnchor:nil,centered:false,pan:nil)
            }) {view=next}
        }
        apply(0,true)
        for _ in 0..<240 {
            let prior=view
            apply(-0.025)
            precondition(view.range.count>=prior.range.count)
            if view.range.lowerBound>0 {precondition(abs(view.index(at:0.37)-anchor)<=1)}
            widths.insert(DeepBufferView.width(view.range.count))
            let target=view
            apply(0.004)
            precondition(view==target)
        }
        precondition(view.travel==0 && widths==[8,16,32,64,128,256,512])
        apply(1,false,true)
        precondition(view.travel==0 && !pinch.active)
        apply(0.1,true)
        precondition(view.zoom>1)
        let prior=view
        apply(-0.3,false,true)
        precondition(view==prior && !pinch.active)
        apply(-0.1,true)
        precondition(view.travel==0)
        print("Trackpad: 128 Mi samples, 7 strides, anchor, lift jitter, end and new gesture passed")
    }

    private static func cursorBoundaries(_ id:FleetBinding) {
        let rates=(1...2500).filter {pxieTriggerDivider(UInt32($0)) != 0}
        let key=ScopeInput(card:id,channel:0)
        var count=0
        for n in LiveRefSettings.recordSizes {
            let cut=n>65536 ? 512:32
            let bins=[ScopeBand(first:0,last:cut-1,low:1,high:1),ScopeBand(first:cut,last:n-1,low:2,high:2)]
            for divisor in rates {
                for fraction in [0.0,0.05,0.125,0.251,0.6,1.53] {
                    for shift in [0.0,113571.0,-170.5] {
                        let clock=ScopeClock(samples:n,stepNS:0.4*Double(divisor),zero:Double(n/2)+fraction,shiftPS:shift)
                        let line=ScopeLine(input:key,clock:clock,bands:bins,millivolts:true,corrected:false,lanes:"")
                        let detail=ScopeLine(input:key,clock:clock,bands:[.init(first:0,last:0,low:1,high:1)],
                                             millivolts:true,corrected:false,lanes:"")
                        let first=clock.time(0),at=clock.time(cut),end=clock.time(n)
                        precondition(line.read(first)?.low==1 && line.read(first.nextDown)==nil)
                        precondition(line.read(at.nextDown)?.low==1 && line.read(at)?.low==2)
                        precondition(detail.read(first)?.low==1 && detail.read(first.nextDown)==nil)
                        precondition(line.read(end.nextDown)?.low==2 && line.read(end)==nil)
                        count+=1
                    }
                }
            }
        }
        let stream=ScopeClock(samples:2,stepNS:50,zero:1,latest:true)
        let right=ScopeLine(input:key,clock:stream,bands:[.init(first:1,last:1,low:2,high:2)],
                            millivolts:false,corrected:false,lanes:"")
        precondition(right.read(0)?.low==2 && right.read(Double.zero.nextUp)==nil && right.read(.nan)==nil)
        let full=ScopeSpan(lower:-10000,upper:10000)
        var camera=ScopeCamera()
        camera.zoom(1e6,full:full,anchor:0.5,minimum:3.2)
        let slower=camera.visible(full,minimum:8000)
        precondition(slower.width==8000 && slower.time(0.5)==0)
        camera.pan(5000,full:full,minimum:8000)
        precondition(camera.visible(full,minimum:8000).time(0.5)==5000)
        precondition(rates.count==26 && count==7488)
        print("Cursor: \(count) clocks, exact envelope boundaries, rolling endpoint and zoom after a rate change passed")
    }

    static func discovery(_ rows:[FleetDevice])async throws {
        let desk=DeskModel(),group=desk.scopeGroup,count=Counter()
        let console=DeskFleetConsole(inventory:{_ in _=count.next();return rows})
        // Retain an unfinished legacy handshake on the main actor. Neither
        // the idle poll nor the explicit launch may open a competing lease.
        desk.deviceRead=Task {DeskObservation(.idle)}
        let idle=await group.discover(console,desk:desk)
        precondition(!idle && console.rows.isEmpty && count.value==0)
        let launch=Task {await group.discover(console,desk:desk,force:true,launch:true)}
        try await FleetDesktopTests.awaitState {group.resolvingLaunch}
        precondition(!console.scanning && count.value==0)
        let second=await group.discover(console,desk:desk,force:true,launch:true)
        precondition(!second)
        desk.deviceRead=nil
        let denied=DeskDiscovery(inventory:{fatalError("Concurrent legacy query")},stamp:{[]},
                                 check:{fatalError()},connect:{fatalError()})
        await desk.refreshDevices(force:true,using:denied)
        let complete=await launch.value
        precondition(complete && !group.resolvingLaunch && count.value==1)
        precondition(console.selected.members.map(\.id)==rows.map(\.id))
        let first=group.selected(console.selected)!
        let plan=try LiveBusPlan(first.settings,listener:rows[1].id)
        try group.adopt(plan,aligned:false,console:console)
        precondition(group.mode(console.selected) == .shared && first.busPlan==plan)
        desk.deviceRead=Task {DeskObservation(.idle)}
        let cancelled=Task {await group.discover(console,desk:desk,force:true,launch:true)}
        try await FleetDesktopTests.awaitState {group.resolvingLaunch}
        cancelled.cancel()
        let done=await cancelled.value
        precondition(!done && !group.resolvingLaunch && count.value==1 && !group.anyRunning)
        desk.deviceRead=nil
        desk.devicesSleeping=true
        let sleeping=await group.discover(console,desk:desk,force:true,launch:true)
        precondition(!sleeping && count.value==1)
        print("Inventory handoff: legacy first, group first, duplicate, cancellation, sleep and pinned launch passed")
    }

    // Keep a real read pending while the user edits the trigger, requests
    // a rescan or claims the receiver. The injected reader never opens IOKit.
    private static func idlePoll(_ rows:[FleetDevice])async throws {
        let desk=DeskModel(),group=desk.scopeGroup,reads=Counter(),gate=DispatchSemaphore(value:0)
        let console=DeskFleetConsole(inventory:{_ in
            let n=reads.next()
            if (2...5).contains(n) {precondition(gate.wait(timeout:.now()+10) == .success)}
            if n==5 {return []} // stale result after an acquisition has claimed the card
            if n==7 {return [rows[0],rows[1].blocked("Disconnected")]}
            if n>=8 {throw SD200Plan.changed}
            return rows
        },prepare:{_ in fatalError("Unexpected acquisition")})
        await console.refresh(force:true)
        group.reconcile(console)
        let cards=group.cards(console.selected),a=cards[0],b=cards[1]
        let input=ScopeInput(card:a.id,channel:1)
        group.inspect(input,console:console)
        let target=HardwareTriggerSource(card:b.id,connector:1)
        let changes=Counter()
        let tokens=[console.objectWillChange,group.objectWillChange,a.objectWillChange,b.objectWillChange].map {
            $0.sink {_ in _=changes.next()}
        }
        defer {tokens.forEach {$0.cancel()}}
        let scanChanges=Counter()
        let scanToken=console.scanState.objectWillChange.sink {_ in _=scanChanges.next()}
        defer {scanToken.cancel()}
        let poll=Task {await group.discover(console,desk:desk)}
        try await FleetDesktopTests.awaitState {reads.value==2}
        precondition(console.scanning && !console.showingScan && target.enabled(console))
        let duplicate=await group.discover(console,desk:desk)
        precondition(!duplicate && reads.value==2 && changes.value==0)
        gate.signal()
        let completed=await poll.value
        precondition(completed && !console.scanning && changes.value==0 && group.analysisInput(console.selected)==input)
        precondition(scanChanges.value==2 && !console.scanState.active)

        let second=Task {await group.discover(console,desk:desk)}
        try await FleetDesktopTests.awaitState {reads.value==3}
        precondition(target.select(in:cards,console:console,current:a)==b.id)
        group.select(b.id,console:console)
        let manual=Task {await group.discover(console,desk:desk,force:true)}
        gate.signal()
        _=await second.value
        try await FleetDesktopTests.awaitState {reads.value==4}
        precondition(console.scanning && console.showingScan && !target.enabled(console))
        precondition(group.focus(console.selected)==b.id && b.connector==1 && !group.anyRunning)
        gate.signal()
        let refreshed=await manual.value
        precondition(refreshed && !console.scanning && !console.showingScan && target.enabled(console))

        let third=Task {await group.discover(console,desk:desk)}
        try await FleetDesktopTests.awaitState {reads.value==5}
        let stop=StreamStop(),claims=Counter()
        let lease=Task {try await console.ownReference(b.id,stop:stop);_=claims.next()}
        try await FleetDesktopTests.awaitState {console.reserved.contains(b.id)}
        precondition(claims.value==0 && console.scanning && !target.enabled(console))
        gate.signal()
        _=await third.value
        try await lease.value
        precondition(claims.value==1 && console.rows==rows && !target.enabled(console))
        await console.endReference(b.id,stop:stop)
        precondition(reads.value==6 && target.enabled(console) && b.connector==1)
        _=await group.discover(console,desk:desk)
        precondition(!target.enabled(console) && group.reason(console) != nil)
        _=await group.discover(console,desk:desk)
        precondition(console.rows.isEmpty && !target.enabled(console) && console.message != nil)
        let afterError=changes.value
        _=await group.discover(console,desk:desk)
        precondition(reads.value==9 && changes.value==afterError && !console.scanning && !console.showingScan)
        print("Idle inventory: stable controls, editable source, manual refresh, exclusive claim and disconnect passed")
    }

    static func replacement(_ rows:[FleetDevice])async throws {
        let a=rows[0].id,scope=DeskScopeGroup()
        let b=FleetBinding(switchID:a.switchID,controller:a.controller,port:a.port,registryID:a.registryID,
                           serviceID:a.serviceID+1,bdf:a.bdf)
        var fresh=FleetDevice(id:b,state:.ready,referenceLocked:true,canReset:true,detail:"",version:rows[0].version)
        fresh.front=rows[0].front;fresh.liveRefAvailable=true
        let next=fresh,step=Counter()
        let console=DeskFleetConsole(inventory:{_ in step.next()==1 ? [rows[0]]:[next]})
        await console.refresh()
        scope.reconcile(console)
        precondition(scope.focus(console.selected)==a)
        let receiver=scope.receivers[a]!
        receiver.steps=5
        await console.refresh(force:true)
        scope.reconcile(console)
        precondition(scope.focus(console.selected)==a && scope.reason(console) != nil)
        scope.toggle(b,console:console)
        precondition(scope.focus(console.selected)==b && scope.receivers[b]?.steps != 5)
        precondition(scope.reason(console)==nil)
    }

    /// A real ring header, terminal counters and a pair of analog REF
    /// receipts from the virtual card. No hand-built sample geometry.
    private static func groupReceipts(_ path:String)async throws {
        let lead=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
        let shots=try RecordRingTests.load(path,lead)
        let root=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:root)}
        precondition(shots.count==6)
        for points in [65536,262144,1048576] {
            let pair=shots.filter {$0.decoder.settings.points==points}
            precondition(pair.count==2)
            let source=try RecordRingTests.collect(pair.first {$0.decoder.settings.io.bus == .source}!)
            let listener=try RecordRingTests.collect(pair.first {$0.decoder.settings.io.bus == .listener}!)
            var setup=source.frames[0].settings
            setup.io.bus=nil
            let bus=try LiveBusPlan(setup,listener:listener.frames[0].settings.id)
            let plan=try RecordGroupPlan(bus.source,bus:bus,buffer:.init(policy:.fill,limit:2))
            var update=RecordGroupUpdate(source:source,listener:listener),cursor=RecordGroupCursor()
            try update.finish(plan,cancelled:false,cursor:&cursor)
            func retained(_ member:RecordGroupUpdate.Member)throws->LiveRefHistory {
                var h=LiveRefHistory(capacity:2,policy:.fill)
                try h.appendGroup(member,partial:false,seconds:0.2)
                return h
            }
            let url=try RecordFile.save(retained(update.source),listener:retained(update.listener!),in:root)
            let panel=await console(bus.devices.map(device))
            let desk=replayDesk(panel),scope=desk.scopeGroup
            scope.reconcile(panel)
            try scope.adopt(bus,aligned:false,console:panel)
            let rx=scope.receivers[lead]!
            rx.compensateADC=false
            desk.showingLive=true
            desk.openAcquisitionRecordings([points==65536 ? url.appendingPathComponent(RecordFile.manifest):url])
            precondition(rx.openingRecords && !desk.canOpenAcquisitionRecording)
            try await FleetDesktopTests.awaitState {!rx.openingRecords}
            precondition(desk.hardwareCanvas && !desk.showingLive && !panel.usingHardware && desk.canOpenAcquisitionRecording)
            precondition(rx.replayingRecords && rx.canSelectRecord && rx.groupListener?.hits==2)
            precondition(rx.dual && rx.pairHoldoff == .us5000 && rx.busPlan==bus)
            let rate=points==1048576 ? 2500:100
            precondition(rx.io.divider==2500/rate && rx.steps==(rate==2500 ? 60:0))
            let sampler=ScopeSampler()
            for i in [1,0,1] {
                rx.selectRecord(i)
                let scene=scope.scene(panel.selected)
                precondition(scene.traces.map(\.card)==bus.devices)
                let all=try await sampler.read(scene,window:scene.full)
                precondition(all.count==4)
                for (j,frame) in [source.frames[i],listener.frames[i]].enumerated() {
                    let trace=scene.traces[j]
                    precondition(trace.frame?.reference==frame.reference && trace.frame?.segment==i)
                    precondition(trace.clock.samples==frame.points && trace.clock.zero==frame.zero)
                    precondition(trace.clock.stepNS==1000/Double(rate) && trace.clock.shiftPS==0)
                    for sample in [0,1,Int(frame.zero),frame.points-2,frame.points-1] {
                        let at=frame.timeNS(sample)
                        let detail=try await sampler.read(scene,window:.init(lower:at-32,upper:at+32))
                        for ch in 0...1 {
                            let key=ScopeInput(card:trace.card,channel:ch)
                            let v=frame.value(sample,input:ch)
                            let exact=detail[key]!.read(at)!
                            precondition(exact.first==sample && exact.low==v && exact.high==v)
                            let band=all[key]!.read(at)!
                            precondition(band.first<=sample && sample<=band.last && band.low<=v && band.high>=v)
                        }
                    }
                }
            }
            scope.select(bus.listener.id,console:panel)
            precondition(scope.scene(panel.selected).traces.allSatisfy {$0.frame==nil})
            scope.choose(.independent,console:panel)
            precondition(scope.scene(panel.selected).traces.allSatisfy {$0.frame==nil})
            print("Group timeline: \(points) points, \(rate) MS/s, dual 5 ms, both REF records, four channels, exact ends and source replacement passed")
        }
    }

    static func geometry(_ rows:[FleetDevice])async throws {
        let scope=DeskScopeGroup()
        let group=await console(Array(rows.prefix(2)))
        let a=rows[0].id,b=rows[1].id
        scope.reconcile(group)
        let rx=scope.receivers[a]!,peer=scope.receivers[b]!
        rx.selectPoints(4096)
        peer.io.divider=RollingRate.mb80.divisor
        peer.selectPoints(16384)
        peer.pretrigger=250
        rx.history=try RecordWindowTests.run(rx.settings,1...2,capacity:8)
        peer.history=try RecordWindowTests.run(peer.settings,1...1,capacity:8)
        try await FleetDesktopTests.awaitState {rx.preview != nil && peer.preview != nil}
        let scene=scope.scene(group.selected),sampler=ScopeSampler()
        precondition(scene.traces.count==2 && scene.traces[0].clock.stepNS==0.4)
        precondition(scene.traces[1].clock.stepNS==Double(peer.io.divider)*0.4)
        let full=scene.full,mid=ScopeSpan(lower:-12,upper:12)
        let keys=ScopeInput.list([a,b])
        var layout=ScopeLayout()
        layout.solo(keys[1],among:keys)
        layout.toggle(keys[1],among:keys)
        precondition(layout.shown(keys)==[keys[1]])
        layout.hidden.removeAll()
        precondition(layout.shown(keys)==keys && Set(keys.map(\.name)).count==4)
        let far=ScopeSpan(lower:214748350.4,upper:214748353.6)
        let labels=(0...5).map {far.label(far.time(Double($0)/5))}
        precondition(Set(labels).count==6)
        let anchor=full.position(0)
        layout.camera.zoom(128,full:full,anchor:anchor,minimum:scene.minimum)
        precondition(abs(layout.camera.visible(full).time(anchor))<0.00001)
        layout.camera.pan(-1e9,full:full)
        precondition(layout.camera.visible(full).lower==full.lower)
        layout.camera.pan(1e9,full:full)
        precondition(abs(layout.camera.visible(full).upper-full.upper)<0.00001)
        var lines=try await sampler.read(scene,window:mid)
        precondition(lines.count==4)
        for key in keys.filter({$0.channel==0}) {
            let line=lines[key]!
            precondition(line.read(0)?.low==150 && line.read(-line.clock.stepNS)?.low == -150)
            precondition(line.read(line.clock.span.upper)==nil)
        }
        let remote=ScopeSpan(lower:scene.traces[0].clock.span.upper+10,upper:scene.traces[0].clock.span.upper+110)
        lines=try await sampler.read(scene,window:remote)
        precondition(lines.count==2 && lines.values.allSatisfy {$0.input.card==b})
        let deep=try DeepViewTests.record(419432,ordinal:8)
        let trace=ScopeTrace.capture(deep.arm.settings,frame:nil,archive:deep,shift:1275)
        let deepScene=ScopeScene(traces:[trace],timing:"")
        let overview=try await sampler.read(deepScene,window:deepScene.full)
        let key=ScopeInput(card:a,channel:0)
        let deepKey=ScopeInput(card:deep.arm.settings.id,channel:0)
        precondition(overview[deepKey]!.bands.count<=4096)
        let one=try await sampler.read(deepScene,window:mid)[deepKey]!
        precondition(one.read(1.275)?.low==100 && one.read(0.875)?.low == -100)
        precondition(one.read(one.clock.span.lower-1)==nil)
        let memory=try RollingMemory(rate:.mb80,capacityMiB:16)
        let values=(0..<16384).flatMap {i -> [Int16] in [Int16((i%511)<<6),Int16(-(i%511)<<6)]}
        try memory.append(values.withUnsafeBytes {Data($0)},tail:Data(),at:0,frames:1,highWater:1,us:10) {true}
        let m=FleetPlan.Member(id:a,rate:.mb80,windowMiB:16)
        let stream=ScopeTrace.stream(m,memory,memory.progress)
        let last=ScopeScene(traces:[stream],timing:"")
        precondition(last.full.upper==0 && last.full.width==Double(16383)*1e9/m.rate.samplesPerSecond)
        // Equal geometry and file identity do not make two segments
        // interchangeable. Reuse one sampler through both transitions.
        let groupID=UUID()
        for segment in [0,1,0] {
            let coarse=Int16(segment*93+17)<<6
            let words=[coarse,coarse,-coarse,-coarse,coarse,coarse,-coarse,-coarse]
            let reference=ScopeTrace(card:a,clock:.init(samples:4,stepNS:0.4,zero:2),
                lanes:ScopeFrame.pairNames,revision:groupID,finite:words.withUnsafeBytes {Data($0)},segmentIndex:segment)
            let testScene=ScopeScene(traces:[reference],timing:"")
            let picked=try await sampler.read(testScene,window:testScene.full)
            precondition(picked[key]?.read(0)?.low==Double(coarse>>6))
        }
        let tail=try await sampler.read(last,window:.init(lower:-4000,upper:0))
        precondition(tail[key]?.read(0)?.high==Double(16383%511))
        let gate=ScopeSpan(lower:stream.clock.time(16255),upper:stream.clock.time(16383))
        let stats=try await sampler.metrics(last,gate:gate)
        let mean=(16255..<16383).reduce(0.0) {$0+Double($1%511)}/128
        precondition(stats[key]?.count==128 && stats[key]?.mean==mean)
        precondition(stats[.init(card:a,channel:1)]?.mean == -mean)
        let onePoint=ScopeSpan(lower:stream.clock.time(1),upper:stream.clock.time(2))
        let small=try await sampler.metrics(last,gate:onePoint)
        precondition(stream.clock.samples(in:onePoint)==1..<2 && small.isEmpty)
        let large=try await sampler.metrics(deepScene,gate:deepScene.full)
        precondition(large.isEmpty)
        precondition(tail[key]?.read(-stream.clock.stepNS)?.high==Double(16382%511))
        scope.choose(.shared,console:group)
        let pending=scope.scene(group.selected)
        precondition(pending.traces.allSatisfy {$0.frame==nil})
        let plan=rx.busPlan!
        let event=try BusMock.pair(plan,1,after:nil)
        let origin=LiveBusTiming.Origin(event.source,event.listener)!
        let reference=LiveBusTiming.ClockReference(
            source:a,listener:b,sourceOrdinal:0,listenerOrdinal:1,
            sourceTable:event.source.tableSHA256!,listenerTable:event.listener.tableSHA256!,
            preset:plan.source.io.frontPreset!,
            alignment:LiveBusTiming.Backplane(firstTick:origin.epoch-18,fractionalPS:1729,triggerTick:origin.epoch)!,
            residualPS:5)
        var paired=LiveBusHistory(plan,calibration:nil,clock:reference)
        try paired.append(event,seconds:1)
        rx.publish(paired)
        try await FleetDesktopTests.awaitState {rx.presentation?.listener != nil}
        let shared=scope.scene(group.selected)
        precondition(shared.traces.map(\.card)==[a,b] && shared.traces.allSatisfy {$0.frame != nil})
        let bands=try await sampler.read(shared,window:shared.full)
        precondition(bands.count==4 && bands[key]!.clock==shared.traces[0].clock)
        precondition(shared.traces[1].clock.shiftPS==0)
        rx.timeAxis = .backplane
        let corrected=scope.scene(group.selected)
        let remoteInput=ScopeInput(card:b,channel:0)
        let midpoint=event.listener.points/2
        precondition(!corrected.warning && corrected.traces[1].clock.shiftPS==113571)
        let point=try await sampler.read(corrected,window:.init(lower:110,upper:115))[remoteInput]!
        precondition(abs(point.clock.time(midpoint)-113.571)<1e-9)
        precondition(point.read(113.571)?.first==midpoint)
        for shift in [-113571.0,-170.5,177.25,113571] {
            let trace=ScopeTrace.capture(plan.listener,frame:event.listener,shift:shift)
            let clock=trace.clock
            let expected=LiveRefAxis(plan.listener,frame:event.listener,zoom:64,offsetPS:shift)
            for index in [0,midpoint-2,midpoint,midpoint+1,event.listener.points-1] {
                precondition(abs(clock.time(index)-expected.tickNS(index))<1e-9)
                precondition(abs(clock.index(clock.time(index))-Double(index))<1e-8)
            }
        }
        scope.choose(.independent,console:group)
        let solo=scope.scene(group.selected)
        precondition(solo.traces.first {$0.card==a}?.frame==nil)
        precondition(solo.traces.first {$0.card==b}?.frame?.settings.id==b)
        precondition(solo.traces.allSatisfy {$0.clock.shiftPS==0})
    }

    private final class Counter:@unchecked Sendable {
        private let lock=NSLock()
        private var count=0
        var value:Int {lock.withLock {count}}
        func next()->Int {lock.withLock {count+=1;return count}}
    }
    // Mount the real application root with a single non-AB slot and
    // with the usual two slots. The only source is this injected reader.
    private static func startup(_ folder:URL,ports:[Int])async throws {
        let list=rows(ports),counter=Counter(),pair=ports.count==2
        let prefix=pair ? "scope-dual":"scope-auto"
        let chassis=Chassis([FleetDesktopTests.F.bridge()]+list.map {row in
            FleetDesktopTests.device(row.id.port,service:row.id.serviceID)
        })
        let status=try DeskDiscovery.decode(chassis)
        let reader=DeskDiscovery(inventory:{status},stamp:{[]},check:{fatalError()},connect:{fatalError()})
        let panel=DeskFleetConsole(inventory:{_ in list},prepare:{plan in
            let memories=try Dictionary(uniqueKeysWithValues:plan.members.map {member in
                (member.id,try RollingMemory(rate:member.rate,capacityMiB:member.windowMiB))
            })
            _=counter.next()
            return Burst(plan,memories:memories)
        })
        // The hardware launch must be idle even when discovery finishes
        // before the first window can appear. No SwiftUI onAppear required.
        let idlePanel=DeskFleetConsole(inventory:{_ in list},prepare:{_ in
            fatalError("Hardware launch must not start a stream")
        })
        let idle=DeskModel(discovery:reader,fleet:idlePanel)
        idle.beginNativeWorkspace(arguments:["desk-trigger"])
        precondition(idle.hardwareCanvas && !idle.devices.followStartup && idle.inGroupWorkspace)
        await idle.refreshDevices()
        _=await idle.scopeGroup.discover(idlePanel,desk:idle,force:true)
        await idle.refreshDevices(force:true)
        precondition(idle.hardwareCanvas && !idle.showingLive && !idle.scopeGroup.anyRunning)
        precondition(idle.scopeGroup.softwareEntry==nil && !idlePanel.usingHardware)
        precondition(idlePanel.selected.members.map { $0.id.port }==ports)
        let model=DeskModel(discovery:reader,fleet:panel)
        model.beginNativeWorkspace(arguments:[])
        await model.refreshDevices(force:false)
        precondition(model.showingLive && model.groupStream && !model.hardwareCanvas && model.scopeGroup.softwareEntry != nil)
        let bounds=NSRect(x:0,y:0,width:1130,height:735)
        let display=DeskWorkspace(desk:model,language:DeskLanguage()).frame(width:bounds.width,height:bounds.height)
        let host=NSHostingView(rootView:display)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.appearance=NSAppearance(named:.darkAqua)
        host.frame=bounds;window.contentView=host
        defer {window.contentView=nil;window.close()}
        func modelAtPlot(_ view:NSView)->DeskModel? {
            if let point=view as? PlotTrackpad.Receiver {return point.desk}
            for child in view.subviews {if let result=modelAtPlot(child) {return result}}
            return nil
        }
        func pickTrigger(_ segment:Int) {
            func controls(_ view:NSView)->[NSSegmentedControl] {
                (view as? NSSegmentedControl).map {[$0]} ?? view.subviews.flatMap(controls)
            }
            host.layoutSubtreeIfNeeded()
            let row=controls(host).filter { control in
                // A split Record menu also has two segments, with no persistent selection.
                control.segmentCount==2 && control.selectedSegment>=0 && control.convert(control.bounds,to:host).maxY<=60
            }
            guard row.count==1,let mode=row.first,mode.window===window,mode.isEnabled,
                  mode.selectedSegment==1-segment,let target=mode.target,let action=mode.action else {
                fatalError("Expected one active trigger switch in the toolbar")
            }
            mode.selectedSegment=segment
            precondition(mode.sendAction(action,to:target))
        }
        func checkPort() {
            precondition(modelAtPlot(host)?.frame.metadata.details["physicalPort"]==String(ports[0]))
            precondition(modelAtPlot(host)?.frame.source=="PXIe-5160 · P\(ports[0]) · Live")
        }
        host.layoutSubtreeIfNeeded()
        try await FleetDesktopTests.awaitState {
            counter.value==1 && modelAtPlot(host)?.livePort==ports[0] && (modelAtPlot(host)?.serial ?? 0)>1
        }
        precondition(model.scopeGroup.softwareEntry==nil && panel.usingHardware && !model.scopeGroup.anyRunning)
        precondition(panel.selected.members.map { $0.id.port }==ports)
        checkPort()
        try await Task.sleep(nanoseconds:250_000_000)
        try FleetDesktopTests.save(host,prefix+"-running",folder)
        let capture=DeskScopeCapture(desk:model,console:panel,scope:model.scopeGroup,hardware:false,switchTrigger:{})
        // STOP can win the race with the first preview at the new width.
        // The previous decoded page must not replace the selected width.
        let requested=pair ? 32768:8192
        let beforeStop=modelAtPlot(host)!
        capture.selectWindow(requested,memory:capture.active!,analysis:beforeStop)
        precondition(beforeStop.analysisSamples==requested)
        if pair {
            // Switch while both rings are running. The handler must wait
            // for STOP and freeze the last frame before changing tabs.
            pickTrigger(1)
        } else {
            capture.stop()
            try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning && panel.frozen != nil}
            await model.refreshDevices(force:true)
            try await FleetDesktopTests.awaitState {modelAtPlot(host)?.frame.metadata.details["physicalPort"]==String(ports[0]) && modelAtPlot(host)?.serial != 1}
            checkPort()
            try await FleetDesktopTests.awaitState {
                let stopped=modelAtPlot(host)
                return (stopped?.historyTrace?.span ?? stopped?.frame.count)==requested
            }
            precondition(counter.value==1 && !capture.running)
            model.openBuffer()
        }
        try await FleetDesktopTests.awaitState {model.hardwareCanvas && modelAtPlot(host)?.serial==1}
        precondition(!model.scopeGroup.anyRunning && !panel.usingHardware && counter.value==1)
        precondition(model.inGroupWorkspace && !model.showingFleet && panel.unsaved==0 && panel.records.isEmpty)
        precondition(panel.frozen?.clips.keys.map(\.port).sorted()==ports)
        try FleetDesktopTests.save(host,prefix+"-hardware",folder)
        pickTrigger(0)
        try await FleetDesktopTests.awaitState {counter.value==2 && panel.usingHardware && !model.hardwareCanvas}
        try await FleetDesktopTests.awaitState {modelAtPlot(host)?.livePort==ports[0] && (modelAtPlot(host)?.serial ?? 0)>1}
        try await Task.sleep(nanoseconds:180_000_000)
        let runningPlot=modelAtPlot(host)!
        precondition(!runningPlot.keepsRecentFrames && runningPlot.history.isEmpty)
        precondition(runningPlot.analysisSamples==requested)
        runningPlot.trigger.holdoff=15000
        runningPlot.armed=true
        let focus=model.scopeGroup.analysisInput(panel.selected)!
        try await FleetDesktopTests.awaitState {model.scopeGroup.software[focus]?.armed==true}
        let last=runningPlot.frame
        panel.keepOnStop(true,group:panel.selected.id)
        panel.keepOnStop(false,group:panel.selected.id)
        capture.stop()
        try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning && panel.frozen != nil}
        try await FleetDesktopTests.awaitState {modelAtPlot(host)?.frame.metadata.details["physicalPort"]==String(ports[0])}
        precondition(counter.value==2 && panel.unsaved==0 && panel.records.isEmpty && !capture.running)
        precondition(last.values==capture.frozenClip?.frame.values && panel.frozen?.clips.count==ports.count)
        let frozenMeters=DeskStreamReading.frozen(panel.frozen!.live)
        precondition(frozenMeters.map(\.id)==panel.selected.ordered.map(\.id))
        for meter in frozenMeters {
            let track=panel.frozen!.live.tracks.first {$0.id==meter.id}!
            let final=track.recording.memory.progress
            precondition(meter.finished && meter.progress.retained==final.retained && meter.seconds>0 &&
                         meter.progress.throughput==final.throughput && meter.progress.throughput>0)
        }
        try await Task.sleep(nanoseconds:240_000_000)
        guard let stopped=modelAtPlot(host) else {fatalError("Missing frozen plot")}
        precondition(stopped.history.isEmpty && stopped.serial>1)
        precondition(stopped.armed && stopped.trigger.holdoff==15000 && stopped.frame.values==last.values)
        precondition((stopped.historyTrace?.span ?? stopped.frame.count)==requested)
        print("Live STOP and restart preserved",requested,"samples on",ports)
        try FleetDesktopTests.save(host,prefix+"-frozen",folder)
        print("Root startup:",ports,"auto-run, hardware idle, software resumes once, frozen frame with transient RAM history")
    }

    private final class CapturedGroup:FleetPreview {
        let plan:FleetPlan
        let tracks:[FleetBuffer.Track]
        let memories=[FleetBinding:RollingMemory]()
        let finished=Set<FleetBinding>()
        let failures=[FleetBinding:String]()
        let fractions=[FleetBinding:Double]()
        init(_ plan:FleetPlan,_ tracks:[FleetBuffer.Track]) {self.plan=plan;self.tracks=tracks}
        func stop(_ member:FleetBinding?) {}
        func acquire()throws->FleetArchive {try .buffer(FleetBuffer(plan:plan,tracks:tracks))}
    }
    private static func groupedBuffer(_ url:URL,folder:URL)async throws {
        let viewer=DeskModel(),scope=viewer.scopeGroup
        let value=try await Task.detached {try FleetArchive.open(url)}.value
        guard case .buffer(let data)=value else {fatalError("Expected a shared analog recording")}
        let inventory=data.tracks.map {track -> FleetDevice in
            var row=device(track.id)
            row.front=track.witness.front.front.preset
            return row
        }
        let panel=DeskFleetConsole(inventory:{_ in inventory},prepare:{CapturedGroup($0,data.tracks)})
        await panel.refresh()
        panel.edit {$0=data.plan}
        let plan=panel.selected
        precondition(plan.members.count>=3 && plan.buffer?.segments==2)
        precondition(panel.reason(plan)==nil,panel.reason(plan) ?? "Invalid group")
        panel.start()
        try await FleetDesktopTests.awaitState {!panel.busy && !panel.scanning}
        scope.reconcile(panel)
        guard let item=panel.displayedRecording else {fatalError(panel.notice ?? "Missing capture")}
        scope.bufferPosition=(item.id,1,2)
        viewer.groupStream=true
        viewer.hardwareCanvas=true
        viewer.triggerTab=1
        let bounds=NSRect(x:0,y:0,width:1130,height:735)
        let display=DeskLiveReference(desk:viewer,console:panel).frame(width:bounds.width,height:bounds.height)
            .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink).background(DeskColor.background)
        let host=NSHostingView(rootView:display)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false;window.appearance=NSAppearance(named:.darkAqua)
        host.frame=bounds;window.contentView=host
        defer {window.contentView=nil;window.close()}
        func readers(_ view:NSView)->[DeskModel] {
            if let m=(view as? PlotTrackpad.Receiver)?.desk {return [m]}
            return view.subviews.flatMap(readers)
        }
        host.layoutSubtreeIfNeeded()
        for (n,member) in plan.ordered.enumerated() {
            if n>0 {scope.inspect(.init(card:member.id,channel:n%2),console:panel)}
            try await FleetDesktopTests.awaitState {
                let views=readers(host)
                return views.count==1 && views[0].serial>1 && views[0].livePort==member.id.port &&
                    views[0].liveGrid?.page==views[0].page.id
            }
            let model=readers(host)[0]
            let expected=try data.frame(member.id,segment:1,page:2)
            precondition(model.frame.metadata.record==2 && model.frame.first==expected.first)
            precondition(model.frame.values==expected.values && panel.selected.source==plan.source)
            if n==1 {try FleetDesktopTests.save(host,"scope-group-segment",folder)}
        }
        print("Three-module shared buffer: segment 2, page 2, native samples and one axis across every reader")
    }

    // Enter the hardware page directly. Every scan is backed by the
    // injected inventory and no call can reach a real acquisition.
    static func quadHardwarePage(_ desk:DeskModel,_ panel:DeskFleetConsole,_ folder:URL)async throws {
        let bounds=NSRect(x:0,y:0,width:1040,height:680)
        let page=DeskFleetPanel(desk:desk,console:panel,pageMode:.devices)
            .frame(width:bounds.width,height:bounds.height)
            .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink).tint(DeskColor.accent)
        let host=NSHostingView(rootView:page)
        let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
        window.isReleasedWhenClosed=false
        window.appearance=NSAppearance(named:.darkAqua)
        defer {window.contentView=nil;window.close()}
        let scope=desk.scopeGroup
        precondition(scope.receivers.isEmpty)
        host.frame=bounds;window.contentView=host
        host.layoutSubtreeIfNeeded()
        try await FleetDesktopTests.awaitState {!panel.scanning && scope.selected(panel.selected) != nil}
        let row=panel.rows[0]
        guard let rx=scope.selected(panel.selected),rx.selectSampling(OneChannel(1),on:row) else {
            fatalError("Hardware page did not attach the ADC input")
        }
        // Wait across a full heartbeat. A stable inventory cannot reset
        // the converter, move the comparator, or replace the receiver.
        let expected=rx.settings
        try await Task.sleep(nanoseconds:2_300_000_000)
        host.layoutSubtreeIfNeeded()
        precondition(scope.selected(panel.selected) === rx && rx.settings==expected &&
                     rx.settings.inputs==[1] && !rx.running && !panel.usingHardware)
        try FleetDesktopTests.save(host,"scope-quad-hardware",folder)
        rx.rememberQuad(try quadMeasurement(row.id,0,nil))
        rx.rememberQuad(try quadMeasurement(row.id,1,175))
        precondition(rx.quadMeasurement==nil && rx.quadNote==nil)
        rx.rememberQuad(try quadMeasurement(row.id,1,nil))
        precondition(rx.quadMeasurement?.count==4 && rx.quadNote != nil && rx.savedQuad==nil &&
                     QuadCalibrationCache.shared.current(rx.settings)?.order==testOrder)
        try await Task.sleep(nanoseconds:200_000_000)
        host.layoutSubtreeIfNeeded()
        try FleetDesktopTests.save(host,"scope-quad-reference",folder)
        rx.clearQuad()
        precondition(rx.quadMeasurement?.count==4 && rx.quadNote==nil &&
                     QuadCalibrationCache.shared.current(rx.settings)==nil)
        precondition(rx.selectSampling(OneChannel(0),on:row) && rx.quadMeasurement==nil)
        precondition(rx.selectSampling(OneChannel(1),on:row) && rx.quadMeasurement?.count==4)
    }

    static func render(_ folder:URL)async throws {
        let chassis=Chassis([DeskBusFixture.bridge(),FleetDesktopTests.device(2),FleetDesktopTests.device(3)])
        let inventory=await console(chassis.fleetDevices())
        let inspector=DeskModel(discovery:.live,fleet:inventory)
        let status=try DeskDiscovery.decode(chassis)
        let binding=DeskBinding(status,host:[1])
        inspector.devices.displaying=true
        inspector.devices.observation = .init(.ready,status,binding)
        let cards=inspector.devices.list
        let p2=cards.firstIndex {$0.port==2 && $0.channels==2}!
        let p3=cards.firstIndex {$0.port==3 && $0.channels==2}!
        precondition(inspector.showModule(p2,binding:binding,endpoint:cards[p2]))
        precondition(inspector.selectJack(p2,input:1,trigger:false,expected:binding))
        precondition(inspector.showModule(p3,binding:binding,endpoint:cards[p3]))
        precondition(inspector.selectJack(p3,input:0,trigger:true,expected:binding))
        precondition(inspector.showModule(p2,binding:binding,endpoint:cards[p2]))
        precondition(inspector.devices.input==1 && !inspector.devices.trigger)
        let summary=NSHostingView(rootView:HStack(spacing:0) {
            DeskDeviceWorkspace(desk:inspector)
            DeskDivider(vertical:true)
            DeskHardwareInfo(desk:inspector).frame(width:322).background(DeskColor.panel)
        }.frame(width:1440,height:900).background(DeskColor.panel).foregroundStyle(DeskColor.ink)
            .environment(\.colorScheme,.dark).tint(DeskColor.accent))
        let hardwareWindow=NSWindow(contentRect:NSRect(origin:.zero,size:summary.fittingSize),
                                    styleMask:[.borderless],backing:.buffered,defer:false)
        hardwareWindow.isReleasedWhenClosed=false
        hardwareWindow.contentView=summary
        try await Task.sleep(nanoseconds:200_000_000)
        summary.layoutSubtreeIfNeeded()
        try FleetDesktopTests.save(summary,"hardware-chassis",folder)
        for jack in DeskSMBJack.allCases {
            let pick=DeskSMBSelection(jack,in:inspector.devices,index:p3)!
            precondition(inspector.inspectJack(pick) && inspector.devices.selectedJack?.id==pick.id)
            precondition(inspector.devices.selected==p3 && !inspector.devices.trigger)
            try await Task.sleep(nanoseconds:150_000_000)
            summary.layoutSubtreeIfNeeded()
            precondition(hardwareWindow.sheets.isEmpty)
            try FleetDesktopTests.save(summary,"hardware-"+jack.rawValue,folder)
        }
        precondition(inspector.selectJack(p3,input:0,trigger:false,expected:binding))
        precondition(inspector.devices.selectedJack==nil)
        precondition(inspector.showModule(p2,binding:binding,endpoint:cards[p2]) && inspector.devices.input==1)
        let stale=DeskSMBSelection(.clockIn,in:inspector.devices,index:p2)!
        precondition(inspector.inspectJack(stale))
        inspector.devices.observation = .init(.ready,status,DeskBinding(status,host:[2]))
        precondition(inspector.devices.selectedJack==nil && !inspector.inspectJack(stale))
        hardwareWindow.close()

        let settings=await console(rows([2,3]))
        settings.toggle(settings.rows[1].id)
        let before=settings.selected
        for mode in ["scope-module-live","scope-module-hardware"] {
            try await FleetDesktopTests.render(settings,name:mode,size:NSSize(width:1040,height:680),folder:folder)
            precondition(settings.selected==before && before.members.count==1)
        }
        try await startup(folder,ports:[7])
        try await startup(folder,ports:[2,3])
        if let fixture=ProcessInfo.processInfo.environment["SCOPEDESK_TEST_THREE_BUFFER"] {
            try await groupedBuffer(URL(fileURLWithPath:fixture).standardizedFileURL,folder:folder)
        }
        for (name,ports) in [("scope-pair",[2,3]),("scope-independent",[2,3]),("scope-phase",[2,3]),
                             ("scope-quad",[9]),("scope-solo",[9]),("scope-stream",[2,3,7]),("scope-joint",[2,3,7]),
                             ("scope-recordings",[2,3]),("scope-many",[0,1,2,3,5,6,7,8,9])] {
            let desk=DeskModel(),scope=desk.scopeGroup
            let panel:DeskFleetConsole
            if name=="scope-recordings" {
                panel=try await recordedPanel()
                let retained=panel.records.map(\.id),selection=panel.shown
                scope.panel = .devices
                try await FleetDesktopTests.render(panel,name:"scope-devices",size:NSSize(width:1040,height:680),folder:folder)
                precondition(retained.count==2 && selection != nil && panel.shown==selection && panel.records.map(\.id)==retained)
                scope.panel=nil
                scope.showRecordings(panel)
                precondition(scope.panel == .recordings && panel.shown==selection)
                scope.panel=nil
                try await FleetDesktopTests.render(panel,name:"scope-library",size:NSSize(width:1130,height:735),folder:folder)
            } else if name=="scope-quad" {
                var list=rows(ports);list[0].supportsOneRecord=true;list[0].supportsQuadReference=true
                let cold=await console([coldQuad(list[0].id)])
                cold.chooseHardwareBand(list[0].id,300)
                try await FleetDesktopTests.render(cold,name:"scope-quad-band",size:NSSize(width:1040,height:680),folder:folder)
                panel=await console(list)
                try await quadHardwarePage(desk,panel,folder)
            } else {panel=await console(rows(ports))}
            scope.reconcile(panel)
            desk.hardwareCanvas = !["scope-stream","scope-recordings","scope-many"].contains(name)
            desk.groupStream=true
            desk.showingLive=true
            desk.triggerTab=1
            if name=="scope-pair" || name=="scope-phase" || name=="scope-joint" {
                scope.choose(name=="scope-phase" ? .phase:.shared,console:panel)
                if name=="scope-pair",let rx=scope.selected(panel.selected),let bus=rx.busPlan {
                    var history=LiveBusHistory(bus)
                    try history.append(BusMock.pair(bus,1,after:nil),seconds:1)
                    rx.publish(history)
                    try await FleetDesktopTests.awaitState {rx.presentation?.listener != nil}
                }
            } else if name=="scope-quad",let rx=scope.selected(panel.selected) {
                precondition(rx.settings.inputs==[1] && rx.io.oneChannel==OneChannel(1))
                rx.selectConnector(1)
                rx.selectPoints(16384)
                rx.history=try RecordWindowTests.run(rx.settings,1...2,capacity:8)
                try await FleetDesktopTests.awaitState {rx.preview != nil}
            } else if name=="scope-independent" || name=="scope-solo" {
                for (i,rx) in scope.cards(panel.selected).enumerated() {
                    rx.selectPoints(i==0 ? 262144:65536)
                    rx.io.divider=i==0 ? 1:RollingRate.mb250.divisor
                    rx.history=try RecordWindowTests.run(rx.settings,1...2,capacity:8)
                }
            }
            let content=AnyView(DeskLiveReference(desk:desk,console:panel))
            let bounds=NSRect(x:0,y:0,width:1130,height:735)
            let display=content.frame(width:bounds.width,height:bounds.height)
                .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink)
                .background(DeskColor.background).tint(DeskColor.accent)
            let host=NSHostingView(rootView:display)
            let window=NSWindow(contentRect:bounds,styleMask:[.borderless],backing:.buffered,defer:false)
            window.isReleasedWhenClosed=false
            window.appearance=NSAppearance(named:.darkAqua)
            host.frame=bounds;window.contentView=host
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(nanoseconds:520_000_000)
            host.layoutSubtreeIfNeeded()
            func receivers(_ item:NSView)->[PlotTrackpad.Receiver] {
                if let plot=item as? PlotTrackpad.Receiver {return [plot]}
                return item.subviews.flatMap(receivers)
            }
            let plots=receivers(host)
            guard plots.count==1,let plot=plots.first else {fatalError("Expected one group time axis for \(name)")}
            guard let analysis=plot.desk,plot.history==nil else {fatalError("Separate group chart for \(name)")}
            precondition(!analysis.keepsRecentFrames && analysis.history.isEmpty)
            if ["scope-pair","scope-solo","scope-independent","scope-recordings","scope-quad"].contains(name) {
                try await FleetDesktopTests.awaitState {analysis.serial>1 || scope.selected(panel.selected)?.message != nil}
                precondition(analysis.history.isEmpty && analysis.serial>1 && analysis.livePort==scope.analysisInput(panel.selected)?.card.port,
                             "The regular analysis workspace did not receive \(name)")
                if name=="scope-quad" {
                    precondition(analysis.frame.channels==[ScopeFrame.pairNames[1]])
                    precondition(analysis.primary==analysis.frame.channels[0] && analysis.liveReferenceGuide?.band != nil)
                } else {precondition(DeskPlot.allCases.allSatisfy(analysis.canSelectPlot))}
                if name=="scope-recordings" {
                    precondition(analysis.frame.metadata.details["physicalPort"]==analysis.livePort.map(String.init))
                }
                if name != "scope-recordings" {precondition(analysis.liveReferenceGuide != nil)}
            } else {
                precondition(analysis.serial==1,"Idle group must not receive a simulated record")
            }
            let graph=plot.convert(plot.bounds,to:host)
            let top=host.isFlipped ? graph.minY:bounds.height-graph.maxY
            let bottom=host.isFlipped ? bounds.height-graph.maxY:graph.minY
            precondition(top<171 && bottom>=168,"Footer above chart for \(name) \(graph)")
            precondition(graph.minX >= -1 && graph.maxX<=bounds.width && graph.width>620 && graph.height>280,
                         "Group canvas clipped \(name) \(graph)")
            try FleetDesktopTests.save(host,name,folder)
            if name=="scope-quad" {
                analysis.zoomTime(64)
                try await FleetDesktopTests.awaitState {
                    guard let (page,axis)=analysis.liveGrid,page==analysis.page.id else {return false}
                    return analysis.viewport.range.count<=520 && abs(axis.stepNS-0.2)<1e-12 &&
                        abs(axis.display.width-Double(analysis.viewport.range.count-1)*0.2)<0.001
                }
                try await Task.sleep(nanoseconds:180_000_000)
                try FleetDesktopTests.save(host,name+"-zoom",folder)
                guard let rx=scope.selected(panel.selected) else {fatalError("Missing selected quad input")}
                // Independent synthetic table. No profile is installed on
                // the receiver or attached to the displayed user waveform.
                let model=try quadFit(rx.id,1)
                let detail=DeskQuadDetails(model:model)
                    .environment(\.colorScheme,.dark).foregroundStyle(DeskColor.ink)
                    .background(DeskColor.background)
                let preview=NSHostingView(rootView:detail)
                let size=preview.fittingSize
                precondition(size.width==428 && size.height>135 && size.height<420)
                preview.frame=NSRect(origin:.zero,size:size)
                let inspector=NSWindow(contentRect:preview.frame,styleMask:[.borderless],backing:.buffered,defer:false)
                inspector.isReleasedWhenClosed=false
                inspector.appearance=NSAppearance(named:.darkAqua)
                inspector.contentView=preview
                preview.layoutSubtreeIfNeeded()
                try FleetDesktopTests.save(preview,name+"-coefficients",folder)
                inspector.close()
            }
            if name=="scope-stream" {
                let key=scope.analysisInput(panel.selected)!
                analysis.trigger.mode = .negativePulse
                analysis.trigger.level=7
                analysis.trigger.hysteresis=2.5
                analysis.armed=true
                try await FleetDesktopTests.awaitState {scope.software[key]?.armed==true}
                let saved=scope.software[key]!
                let plan=panel.selected
                desk.hardwareCanvas=true
                try await FleetDesktopTests.awaitState {receivers(host).first?.desk !== analysis}
                try await Task.sleep(nanoseconds:150_000_000)
                try FleetDesktopTests.save(host,"scope-switch-hardware",folder)
                precondition(!scope.anyRunning && !panel.usingHardware && panel.selected==plan)
                desk.hardwareCanvas=false
                try await FleetDesktopTests.awaitState {receivers(host).first?.desk?.armed==true}
                guard let restored=receivers(host).first?.desk else {fatalError("Lost software scope")}
                precondition(restored.trigger==saved.settings && restored.inspector==1 && panel.selected==plan)
                restored.inspector=0
                try await Task.sleep(nanoseconds:180_000_000)
                try FleetDesktopTests.save(host,"scope-switch-software",folder)
            }
            if name=="scope-many" {
                let inputs=ScopeInput.list(panel.selected.members.map(\.id))
                precondition(inputs.count==18 && scope.layout.shown(inputs)==inputs)
                scope.layout.overlay=true
                try await Task.sleep(nanoseconds:180_000_000)
                try FleetDesktopTests.save(host,name+"-overlay",folder)
                let last=panel.rows.last!.id
                scope.select(last,console:panel)
                precondition(scope.focus(panel.selected)==last)
                scope.toggle(last,console:panel,rolling:true)
                precondition(!panel.selected.members.contains {$0.id==last})
                scope.toggle(last,console:panel,rolling:true)
                precondition(ScopeInput.list(panel.selected.members.map(\.id))==inputs)
            }
            if name=="scope-pair" {
                let plan=panel.selected
                let listener=ScopeInput(card:plan.ordered[1].id,channel:1)
                let link=ScopeLiveLink(scope:scope,console:panel,rolling:false,running:false,
                                        scene:{scope.scene(panel.selected,presented:true)})
                analysis.zoomTime(2)
                analysis.cursors=true;analysis.a=5500;analysis.b=9100
                try await FleetDesktopTests.awaitState {
                    guard let (page,axis)=analysis.liveGrid,page==analysis.page.id else {return false}
                    return abs(axis.display.width-Double(analysis.viewport.range.count-1)*axis.stepNS)<0.001
                }
                let before=analysis.liveGrid!.axis
                let left=before.time(analysis.a),right=before.time(analysis.b)
                link.select(listener,analysis)
                try await FleetDesktopTests.awaitState {
                    guard let model=receivers(host).first?.desk,model.serial>1 else {return false}
                    return model.livePort==listener.card.port && model.primary==model.frame.channels[1]
                }
                guard let rx=scope.selected(panel.selected),let focused=receivers(host).first?.desk,
                      let expected=rx.presentation?.listener else {fatalError("Lost listener")}
                precondition(panel.selected==plan && rx.id==plan.source && rx.listenerID==listener.card)
                let desired=try DeskFeed.Clip(reference:expected,window:rx.window)
                precondition(focused.frame.values==desired.frame.values)
                try await FleetDesktopTests.awaitState {focused.liveGrid?.page==focused.page.id && focused.cursors}
                let after=focused.liveGrid!.axis
                precondition(abs(after.display.lower-before.display.lower)<=after.stepNS &&
                    abs(after.display.upper-before.display.upper)<=after.stepNS)
                precondition(abs(after.time(focused.a)-left)<=after.stepNS && abs(after.time(focused.b)-right)<=after.stepNS)
                try await Task.sleep(nanoseconds:120_000_000)
                try FleetDesktopTests.save(host,"scope-listener",folder)
                focused.selectPlot(.spectrum)
                try await FleetDesktopTests.awaitState {focused.current?.spectrum != nil}
                try FleetDesktopTests.save(host,"scope-listener-fft",folder)
                focused.selectPlot(.time)
                focused.inspector=1
                scope.inspect(.init(card:plan.ordered[0].id,channel:0),console:panel)
                try await FleetDesktopTests.awaitState {receivers(host).first?.desk?.livePort==plan.source?.port}
                scope.layout.overlay=true
                scope.layout.solo(.init(card:panel.rows[0].id,channel:0),among:ScopeInput.list(panel.rows.map(\.id)))
                scope.layout.toggle(.init(card:panel.rows[1].id,channel:1),among:ScopeInput.list(panel.rows.map(\.id)))
                try await Task.sleep(nanoseconds:180_000_000)
                try FleetDesktopTests.save(host,name+"-overlay",folder)
            }
            window.contentView=nil;window.close()
        }
        print("Single timeline rendered at 1130×735: solo, mixed rates, shared, overlay, phase, rolling, joint, recording selection, 18 inputs")
    }
}
