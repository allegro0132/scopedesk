import Foundation

extension DeskTests {
    static func checkTriggerJack() async throws {
        var count=0
        for fifty in [false,true] {
            let m=fifty ? 2500:5000
            for rising in [true,false] {
                for width in [0,1,120,m*2] {
                    var draft=DeskJackThreshold(fifty:fifty,rising:rising,automatic:width==0,width:String(width))
                    let lower=rising ? -m+width:-m,upper=rising ? m:m-width
                    precondition(draft.limits==lower...upper && draft.level(at:.nan)==nil &&
                                 draft.level(at:.infinity)==nil && draft.level(at:-0.5)==upper && draft.level(at:1.5)==lower)
                    for i in (-m-1)...(m+1) {
                        draft.level=String(i)
                        let expected=TomicBNCRequest(card:"A",ohm:fifty ? 50:1_000_000,ac:false,
                                                     rising:rising,levelMV:i,widthMV:width)
                        precondition(draft.request("A")==expected)
                        let wanted=min(upper,max(lower,i))
                        precondition(draft.level(at:draft.fraction(Double(i)))==wanted)
                        if expected != nil && width>0 {
                            precondition(draft.requestedReturn==(rising ? i-width:i+width))
                        } else {precondition(draft.requestedReturn==nil)}
                        count+=1
                    }
                    draft.move(to:0)
                    draft.adjust(1)
                    precondition(draft.selected==upper)
                    draft.move(to:1)
                    draft.adjust(-1)
                    precondition(draft.selected==lower)
                }
            }
        }
        precondition(count==120048)
        for bad in ["","-","01","-0","1.2","5 mV","nan","-99999999999999999999",String(Int.max)] {
            var draft=DeskJackThreshold(level:bad)
            precondition(draft.request("A")==nil)
            draft.move(to:0.5)
            precondition(draft.selected==0)
            draft.automatic=false
            draft.width=bad
            precondition(draft.request("B")==nil && draft.limits==nil)
        }
        typealias F=DeskBusFixture
        let desk=DeskModel(streamLibrary:nil)
        let card=F.card(2),b=F.card(3),bridge=F.bridge()
        await desk.refreshDevices(using:F.feed(F.status([bridge,card,b])))
        let edgeA=desk.devices.edgeA,edgeB=desk.devices.edgeB
        precondition(DeskTriggerJack(desk.devices)==nil)
        desk.focusDevice(2,trigger:true)
        guard let jack=DeskTriggerJack(desk.devices),jack.card=="B",desk.currentJackTable(jack)==nil else {throw SD200Plan.changed}
        desk.showSampleInput(2,from:jack)
        precondition(desk.devices.trigger)
        desk.showSampleInput(1,from:jack)
        precondition(desk.devices.input==1 && !desk.devices.trigger && desk.devices.selectedCard=="B")
        desk.focusDevice(2,trigger:true)
        await desk.refreshDevices(force:true,using:F.feed(F.status([bridge,card,F.card(3,service:4114)])))
        desk.focusDevice(2,trigger:true)
        desk.showSampleInput(0,from:jack)
        precondition(desk.devices.trigger && DeskTriggerJack(desk.devices) != jack)
        let old=F.status([bridge,F.card(2,fields:["ProbeVersion":240]),b])
        await desk.refreshDevices(force:true,using:F.feed(old))
        desk.focusDevice(1,trigger:true)
        guard let offline=DeskTriggerJack(desk.devices),offline.card=="A",desk.currentJackTable(offline)==nil
        else {throw ScopeError("TRIG inventory")}
        precondition(desk.devices.edgeA==edgeA && desk.devices.edgeB==edgeB && !desk.armed && desk.sdTransfer==nil)
        let four=F.status([bridge,F.card(2,inputs:4)])
        await desk.refreshDevices(force:true,using:F.feed(four))
        desk.focusDevice(1,trigger:true)
        precondition(DeskTriggerJack(desk.devices)==nil)
        print("TRIG: 120048 request comparisons, full ruler, rebind and navigation checks passed")
    }

    static func checkRangeGuide() async throws {
        typealias F=DeskBusFixture
        typealias Entry=DeskRangeEntry
        for invalid in [""," ","−","+","1.","0.0000","+.","1e2","--40","1 2","40,2","1,000","25000 mV","NaN","∞",
                        "\n5","5\n","123456","99999.9999","３","1.1.1",String(repeating:" ",count:80)+"0"] {
            precondition(DeskSignalExtent.read(invalid)==nil,invalid)
        }
        precondition(DeskSignalExtent.read("  −99999.999 ") == -99_999_999 &&
                     DeskSignalExtent.read("+.001")==1 && DeskSignalExtent.read("-0.1") == -100 &&
                     DeskSignalExtent("4","-4")==nil && SenseChoice.microvolts("12500.001")==nil)
        let spans=TomicProfile.testRanges
        precondition(spans==[50,100,200,500,1000,2000,5000,10000,20000,50000])
        var count=0
        for p in DeskRangePlan.Reserve.allCases {
            for span in spans {
                let limit=(span*500)*(100-p.rawValue)/100
                for peak in [0,1,limit-1,limit,limit+1,span*500+1,25_000_001,99_999_999] {
                    let high=SenseChoice.millivolts(peak),low=SenseChoice.millivolts(-peak)
                    for entry in [Entry(low:low,high:high),Entry(low:low,high:"0"),
                                  Entry(low:"0",high:high),Entry(low:high,high:high)] {
                        let plan=DeskRangePlan(primary:entry,reserve:p)
                        guard let fit=plan.fit(linked:false) else {throw ScopeError("range entry")}
                        let expected=spans.filter { peak<=$0*(500-5*p.rawValue) }
                        precondition(fit.peakUV==peak && fit.smallest==expected.first &&
                                     fit.marginUV(span)==span*500-peak && spans.filter(fit.allows)==expected)
                        precondition(!fit.allows(span+1) && !fit.allows(0) && !fit.allows(Int.max))
                        count+=1
                    }
                }
            }
        }
        precondition(count==960)
        let single=DeskRangePlan(primary:Entry(low:"-85",high:"90"))
        let both=DeskRangePlan(primary:single.primary,other:Entry(low:"899",high:"900"))
        precondition(single.fit(linked:false)?.smallest==200 && both.fit(linked:false)==nil &&
                     both.fit(linked:true)?.smallest==2000)
        precondition(DeskRangePlan(primary:single.primary,other:Entry(low:"0")).fit(linked:true)==nil)
        let desk=DeskModel(streamLibrary:nil)
        guard desk.rangeSelection==nil else {throw ScopeError("empty slot")}
        let old=F.status([F.bridge(),F.card(2,fields:["ProbeVersion":240]),F.card(3,fields:["ProbeVersion":240])])
        await desk.refreshDevices(using:F.feed(old))
        desk.focusDevice(2,input:1)
        guard let linked=desk.rangeSelection,linked.name=="B1",linked.other=="B0",linked.linked else {
            throw ScopeError("offline range")
        }
        desk.confirmSingle=true
        desk.sdDisconnected=true
        let saved=desk.devices.saved
        precondition(!desk.useRange(1000,for:both,selection:linked))
        precondition(!desk.useRange(5010,for:both,selection:linked))
        precondition(desk.sdDisconnected && desk.confirmSingle && desk.devices.b.rangeMV==1000)
        precondition(desk.useRange(2000,for:both,selection:linked))
        precondition(!desk.sdDisconnected && !desk.confirmSingle && !desk.armed && desk.sdTransfer==nil &&
                     desk.devices.saved==saved && desk.devices.b.rangeMV==2000 &&
                     desk.devices.b.secondMV==2000 && desk.devices.a.rangeMV==1000)
        precondition(!desk.useRange(5000,for:both,selection:linked))
        guard let stale=desk.rangeSelection else {throw ScopeError("change")}
        desk.focusDevice(2,input:0)
        precondition(!desk.useRange(5000,for:both,selection:stale))
        desk.focusDevice(2,input:1)
        let cold=F.status([F.bridge(),F.card(2),F.card(3)])
        await desk.refreshDevices(force:true,using:F.feed(cold))
        precondition(!desk.useRange(5000,for:both,selection:stale))
        desk.focusDevice(1,input:1)
        desk.devices.a=SD200FrontSelection(rangeMV:5000,bandMHz:300,independent:true,secondMV:500,secondMHz:175)
        guard let split=desk.rangeSelection,!split.linked,split.name=="A1" else {throw ScopeError("separate")}
        desk.devices.scanning=true
        precondition(!desk.useRange(200,for:single,selection:split))
        desk.devices.scanning=false
        precondition(!desk.useRange(5000,for:both,selection:split))
        precondition(desk.useRange(200,for:single,selection:split))
        precondition(desk.devices.a.rangeMV==5000 && desk.devices.a.secondMV==200 &&
                     desk.devices.a.bandMHz==300 && desk.devices.a.secondMHz==175 && desk.devices.a.independent)
        guard let staleA=desk.rangeSelection else {throw ScopeError("port A")}
        desk.focusDevice(1,trigger:true)
        precondition(desk.rangeSelection==nil && !desk.useRange(2000,for:single,selection:staleA))
        desk.focusDevice(0)
        precondition(desk.rangeSelection==nil)
        let full=F.status(F.prepared(front:true))
        await desk.refreshDevices(force:true,using:F.feed(full))
        desk.focusDevice(1,input:1)
        precondition(desk.rangeSelection==nil && !desk.useRange(2000,for:single,selection:staleA))
        let one=F.status([F.bridge(),F.card(3)])
        await desk.refreshDevices(force:true,using:F.feed(one))
        desk.focusDevice(1)
        precondition(desk.rangeSelection?.name=="B0")
        let four=F.status([F.bridge(),F.card(2,inputs:4)])
        await desk.refreshDevices(force:true,using:F.feed(four))
        desk.focusDevice(1,input:3)
        precondition(desk.rangeSelection==nil && desk.sdTransfer==nil && !desk.armed)
        print("5160 range guide: 960 envelope and reserve checks, linked pair, separate channel, stale draft and rebind passed")
    }

    static func checkBusMap() async throws {
        typealias F=DeskBusFixture
        let bridge=F.bridge(),a=F.card(2),b=F.card(3)
        let cold=F.status([bridge,a,b])
        let active=F.status(F.prepared(front:true))
        let old=F.status([bridge,F.card(2,fields:["ProbeVersion":240]),F.card(3,fields:["ProbeVersion":240])])
        let desk=DeskModel(streamLibrary:nil)
        func show(_ status:InstrumentStatus) async throws -> DeskBusMap {
            await desk.refreshDevices(force:true,using:F.feed(status))
            desk.focusDevice(0)
            guard let map=DeskBusMap(desk.devices) else {throw ScopeError("No 8379 diagram")}
            return map
        }
        let original=try await show(cold)
        precondition(original.connected && original.linked && original.services==2 && original.unplaced==0)
        precondition(!desk.showBusInput(original,port:4,input:0) && !desk.showBusInput(original,port:2,input:-1))
        precondition(!desk.showBusInput(original,port:3,input:2) && !desk.showBusInput(original,port:3,input:1,trigger:true))
        desk.devices.scanning=true
        precondition(!desk.showBusInput(original,port:3,input:1))
        desk.devices.scanning=false
        let edgeA=desk.devices.edgeA,edgeB=desk.devices.edgeB
        for status in [cold,active,old] {
            for port in [2,3] {
                for (input,trigger) in [(0,false),(1,false),(0,true)] {
                    let map=try await show(status)
                    precondition(map.connected==(status != old) && map.switchKnown && map.linked)
                    if status != cold {precondition(!desk.showBusInput(original,port:3,input:1))}
                    precondition(desk.showBusInput(map,port:port,input:input,trigger:trigger))
                    precondition(desk.devices.input==input && desk.devices.trigger==trigger &&
                                 desk.devices.selectedCard==(port==2 ? "A":"B") && desk.devices.jump?.place == .module)
                    precondition(DeskBusMap(desk.devices)==nil && !desk.showBusInput(map,port:port,input:input))
                    precondition(desk.devices.edgeA==edgeA && desk.devices.edgeB==edgeB &&
                                 !desk.sdDisconnected && !desk.armed && desk.sdTransfer==nil)
                }
            }
        }
        let noCard=try await show(F.status([bridge]))
        precondition(!noCard.linked && noCard.slots.allSatisfy{$0.stage == .missing && !$0.canFocus})
        let one=try await show(F.status([bridge,b]))
        precondition(one.services==1 && one.slots[0].stage == .missing && one.slots[1].stage == .bound)
        precondition(!desk.showBusInput(one,port:2,input:0) && desk.showBusInput(one,port:3,input:1))
        func modified(_ card:Endpoint,root:UInt64=99,bar:Int=262144)->Endpoint {
            Endpoint(registryID:card.registryID,switchID:root,port:card.port,bdf:card.bdf,revision:card.revision,
                     channels:card.channels,barBytes:bar,resourced:true,generation:1,lanes:4,probe:card.probe,
                     serviceID:card.serviceID)
        }
        for (first,stage) in [(modified(a,root:101),DeskBusMap.Stage.unrouted),
                              (modified(a,bar:65536),.resources),(F.card(2,inputs:4),.unsupported),
                              (F.card(2,bus:6),.ambiguous),(F.card(2,active:false),.noService),
                              (F.card(2,fields:["IDStatus":2]),.unbound),(F.card(2,fields:["ProbeVersion":240]),.version(240)),
                              (F.card(2,service:b.serviceID),.unbound)] {
            let map=try await show(F.status([bridge,first,b]))
            guard map.slots[0].stage==stage,!map.connected else {throw ScopeError("Wrong connector stage")}
            if !map.slots[0].canFocus {precondition(!desk.showBusInput(map,port:2,input:0))}
        }
        let repeated=try await show(F.status([bridge,a,F.card(2,entry:808,bus:8),b]))
        precondition(repeated.unplaced==2 && !repeated.linked && repeated.slots[0].stage == .ambiguous)
        let crowded=try await show(F.status([bridge,a,b,F.card(6)]))
        precondition(crowded.unplaced==1 && !crowded.connected)
        let pending=try await show(cold)
        desk.sdDisconnected=true
        var extra=cold
        extra.otherTunnelFunctions=1
        let also=try await show(extra)
        precondition(!desk.sdDisconnected && pending != also && !desk.showBusInput(pending,port:2,input:0))
        let blocked=try SD200Target(extra)
        precondition(also.connected && blocked.actions(seconds:4).isEmpty)
        precondition(DeskSetupPlan(blocked,connection:desk.devices.observation,a:.init(),b:.init())==nil)
        for status in [F.status(F.prepared()),active] {
            var changed=status
            changed.otherTunnelFunctions=2
            let none=try SD200Target(changed)
            let full=try SD200Target(status)
            let expected=full.actions(seconds:4).filter { action in
                ![SD200Action.launch,.gate,.shared,.joint,.jointInput,.duo].contains(action)
            }
            precondition(!expected.isEmpty && expected.count<full.actions(seconds:4).count)
            precondition(none.actions(seconds:4)==expected)
        }
        print("8379 graph: 18 destinations, missing, conflicting, unrouted and extra functions, cold prepare and paired operations")
    }

    static func checkSignalPaths() async throws {
        typealias F=DeskBusFixture
        struct Offline:Decodable {
            struct Route:Decodable {
                struct Used:Decodable {let selector:Int}
                let nodes:[Int]
                let inUse:Used?
            }
            let hardwareAccess:Bool
            let examples:[Route]
        }
        let results=URL(fileURLWithPath:"docs/routing-mru-ni.json")
        let oracle=try JSONDecoder().decode(Offline.self,from:Data(contentsOf:results))
        let paths=Set(oracle.examples.filter {$0.inUse==nil && !$0.nodes.isEmpty}.map(\.nodes))
        precondition(!oracle.hardwareAccess && !paths.contains([45,13]) && !paths.contains([41,40]))
        var expected=Set<[Int]>()
        for path in DeskSignalChoice.Path.allCases {
            for slot in DeskSignalChoice.Slot.allCases {
                for source in TickReceiver.allCases {
                    for clock in DeskSignalChoice.Clock.allCases {
                        let value=DeskSignalChoice(path:path,slot:slot,receiver:source,clock:clock)
                        precondition(value.card==(path.shared ? "A":slot.rawValue))
                        precondition((value.menuAction==nil)==(value.jack != nil))
                        precondition(value.graph.isEmpty==(path == .local))
                        if path == .clock {precondition(value.jack==(clock == .output ? .clockOut:.clockIn))}
                        if path == .probe {precondition(value.jack == .pfi1)}
                        expected.formUnion(value.graph)
                    }
                }
            }
        }
        precondition(expected.count==11 && expected.isSubset(of:paths))

        // Independent original NI allocator trace. In particular a diagram
        // must not advertise both A-side outputs as a single configuration.
        struct Reservations:Decodable {
            struct Request:Decodable {
                struct Path:Decodable {let nodes:[Int],selectors:[[Int]]}
                let start:Int,end:Int,inverted:Bool
                let path:Path?
            }
            let hardwareAccess:Bool,deviceTransactions:Bool
            let scenarios:[String:[Request]]
        }
        let data=try Data(contentsOf:URL(fileURLWithPath:"docs/routing-requests-ni.json"))
        let routing=try JSONDecoder().decode(Reservations.self,from:data)
        let reserved=Set(routing.scenarios.values.flatMap{$0}.filter{!$0.inverted}.compactMap{$0.path?.nodes})
        precondition(!routing.hardwareAccess && !routing.deviceTransactions && expected.isSubset(of:reserved))
        for (key,first,option,second) in [("sharedReferenceA",40,19,39),("sharedStartA",39,18,40)] {
            let outputs=routing.scenarios[key]?.filter{$0.end==2}
            guard let pair=outputs,pair.count==2,pair[0].start==first,pair[0].path?.selectors==[[9,option]],
                  pair[1].start==second,pair[1].path==nil else {throw ScopeError("PXI_Trig0 selector conflict")}
        }
        precondition(!reserved.contains([10,11]) && !reserved.contains([45,13]))

        let bridge=F.bridge(),a=F.card(2),b=F.card(3)
        let boot=F.status([bridge,a,b])
        let demo=DeskModel(streamLibrary:nil)
        await demo.refreshDevices(using:F.feed(boot))
        guard let original=DeskSignalMap(demo.devices) else {throw ScopeError("Signal map missing")}
        var changed=demo.devices
        for nodes in [[],[a,b],[bridge,a],[bridge,F.card(2,inputs:4),b],[bridge,a,b,F.card(5)]] {
            changed.observation=F.feed(F.status(nodes)).read(previous:nil,force:true)
            precondition(DeskSignalMap(changed)==nil && !original.current(in:changed))
        }
        for nodes in [[F.bridge(123),a,b],[bridge,F.card(2,entry:80),b],[bridge,a,F.card(3,service:501)]] {
            changed.observation=F.feed(F.status(nodes)).read(previous:nil,force:true)
            precondition(!original.current(in:changed))
        }
        changed=demo.devices
        changed.observation=DeskObservation(.noService,boot,DeskBinding(boot,host:[888]))
        precondition(!original.current(in:changed))
        let bInput=DeskSignalChoice(path:.local,slot:.b)
        precondition(demo.signalMenu(original,choice:bInput)==nil)
        demo.devices.scanning=true
        precondition(!demo.showSignalSettings(original,choice:bInput,mode:nil))
        demo.devices.scanning=false
        demo.devices.rechecking=true
        precondition(!demo.showSignalSettings(original,choice:bInput,mode:nil))
        demo.devices.rechecking=false
        precondition(demo.showSignalSettings(original,choice:bInput,mode:nil))
        precondition(demo.devices.input==1 && demo.devices.selectedCard=="B")
        let legacy=F.status([bridge,F.card(2,fields:["ProbeVersion":240]),F.card(3,fields:["ProbeVersion":240])])
        await demo.refreshDevices(using:F.feed(legacy))
        guard let offline=DeskSignalMap(demo.devices) else {throw ScopeError("Inventory diagram missing")}
        precondition(demo.hardware==nil && demo.signalMenu(offline,choice:bInput)==nil)
        precondition(!demo.showSignalSettings(offline,choice:bInput,mode:.hardware))
        precondition(demo.showSignalSettings(offline,choice:bInput,mode:nil))
        precondition(!demo.armed && !demo.sdDisconnected && demo.sdTransfer==nil)

        let state=F.status(F.prepared(front:true))
        let live=DeskModel(streamLibrary:nil)
        await live.refreshDevices(using:F.feed(state))
        guard let map=DeskSignalMap(live.devices) else {throw ScopeError("Ready diagram missing")}
        let target=try SD200Target(state)
        let options=target.actions(seconds:SD200SingleStreams(target,preferred:live.sdSeconds).seconds)
        var menus=Set<SD200Operation>()
        for path in DeskSignalChoice.Path.allCases {
            for slot in DeskSignalChoice.Slot.allCases {
                let choice=DeskSignalChoice(path:path,slot:slot)
                let old=live.devices.preferred
                let menu=live.signalMenu(map,choice:choice)
                let allowed=choice.menuAction.flatMap {options.contains($0) ? SD200Operation($0):nil}
                precondition(menu==allowed && live.devices.preferred==old)
                precondition(!live.showSignalSettings(map,choice:choice,mode:.prepare))
                if let menu {
                    precondition(live.showSignalSettings(map,choice:choice,mode:menu))
                    precondition(live.devices.preferred==menu && live.devices.selectedCard==choice.card)
                    precondition(live.devices.input==choice.input(in:live.devices))
                    menus.insert(menu)
                } else if choice.jack != nil {
                    precondition(!live.showSignalSettings(map,choice:choice,mode:nil))
                }
                precondition(!live.armed && !live.sdDisconnected && live.sdTransfer==nil && !live.devices.pair.shared)
            }
        }
        precondition(menus.isSuperset(of:[.hardware,.sharedInput,.dual]))
        var alternate=DeskSignalChoice()
        alternate.chooseInput(1)
        alternate.chooseInput(7)
        precondition(alternate.input(in:live.devices)==1 && live.devices.edgeA.input==0)
        live.sdDisconnected=true
        live.devices.edgeA.load1=true
        precondition(live.showSignalSettings(map,choice:alternate,mode:.hardware))
        precondition(!live.sdDisconnected && live.devices.edgeA.input==1 && !live.devices.edgeA.load1)
        precondition(live.devices.sharedEdge.input==0 && live.devices.edgeB.input==1)
        alternate.slot = .b
        alternate.chooseInput(0)
        // Input moves from A to B only after a valid A receipt.
        precondition(!live.showSignalSettings(map,choice:alternate,mode:.hardware))
        precondition(live.devices.selectedCard=="A" && live.devices.edgeB.input==1)
        guard let preset=TomicFrontPreset(snapshot:state.cards[0].probe),
              let key=(0..<1024).lazy.compactMap({SenseChoice(key:$0,preset:preset,version:F.version)}).first
        else {throw ScopeError("Missing fixture for input A")}
        let row=InputReport.publication(key,0,81,InputDeadline.standard.us,0)
        let previous=F.card(2,fields:state.cards[0].probe.merging(row){_,new in new})
        let post=F.status([bridge,previous,F.prepared(front:true)[2]])
        let next=DeskModel(streamLibrary:nil)
        await next.refreshDevices(using:F.feed(post))
        guard let nextMap=DeskSignalMap(next.devices) else {throw ScopeError("Missing input B diagram")}
        precondition(next.showSignalSettings(nextMap,choice:alternate,mode:.hardware))
        precondition(next.devices.selectedCard=="B" && next.devices.edgeB.input==0)
        precondition(!next.sdDisconnected && !next.armed && next.sdTransfer==nil)
        alternate.path = .reference
        alternate.chooseInput(1)
        precondition(live.showSignalSettings(map,choice:alternate,mode:.sharedInput))
        precondition(live.devices.sharedEdge.input==1 && live.devices.selectedCard=="A")
        alternate.path = .local
        precondition(alternate.input(in:live.devices)==0 && alternate.sharedInput==1)
        alternate.inputB=3
        precondition(!live.showSignalSettings(map,choice:alternate,mode:.hardware))
        precondition(live.devices.preferred == .sharedInput && live.devices.selectedCard=="A")
        let timer=DeskModel(streamLibrary:nil)
        await timer.refreshDevices(using:F.feed(F.status(F.beforeTrim())))
        guard let middle=DeskSignalMap(timer.devices) else {throw ScopeError("Calibration-only diagram missing")}
        for source in TickReceiver.allCases {
            let choice=DeskSignalChoice(path:.timer,receiver:source)
            precondition(timer.signalTick(middle,choice:choice)==nil)
            precondition(timer.showSignalSettings(middle,choice:choice,mode:.quiet))
            precondition(timer.devices.jump?.place == .controls && !timer.armed && !timer.sdDisconnected)
            let second=DeskSignalChoice(path:.timer,slot:.b,receiver:source)
            precondition(!timer.showSignalSettings(middle,choice:second,mode:.quiet))
        }
        await live.refreshDevices(using:F.feed(F.status([bridge,a,F.card(3,service:521)])))
        precondition(!map.current(in:live.devices) && live.signalIndex(map,choice:bInput)==nil)
        precondition(!live.showSignalSettings(map,choice:bInput,mode:.hardware))
        print("Signal map: 72 selections, 11 directed NI paths, hotplug, offline navigation and guarded modes")
    }

    static func checkHeldPlan() async throws {
        typealias F=DeskBusFixture
        let bridge=F.bridge(),a=F.card(2),b=F.card(3)
        let bare=F.status([bridge,F.card(2,active:false),F.card(3,active:false)])
        let old=F.status([bridge,F.card(2,fields:["ProbeVersion":240]),F.card(3,fields:["ProbeVersion":240])])
        let cold=F.status([bridge,a,b]),ready=F.status(F.prepared(front:true))
        let target=try SD200Target(ready)
        let model=DeskModel(streamLibrary:nil)
        await model.refreshDevices(using:F.feed(old))
        guard let first=model.planEditor("A"),model.planOffer==nil else {throw ScopeError("No planning slot")}
        for both in [false,true] {
            for seconds in [-1,0,5,901,Int.max] {
                first.store(both,.stream(seconds))
                precondition(model.planOffer==nil)
            }
        }
        let original=model.devices.segmentsA
        var segmentCount=0,streamCount=0
        for both in [false,true] {
            for depth in InputDepth.allCases {
                for point in InputOrigin.allCases {
                    let plan=DeskHeldPlan(devices:model.devices,both:both,size:.segments(depth,point))
                    let offered=DeskSegmentDraft.depths(F.version,joint:both).contains(depth)
                    precondition((plan != nil)==offered)
                    if let plan {
                        precondition(plan.permits(target,currentSeconds:4))
                        segmentCount+=1
                    }
                }
            }
            let seconds=both ? RingReport.duoDurations(version:F.version):RingReport.durations.filter {
                RingReport.accepts($0,version:F.version)
            }
            for n in seconds {
                guard let held=DeskHeldPlan(devices:model.devices,both:both,size:.stream(n)) else {
                    throw ScopeError("Missing stream size")
                }
                let allowed=held.permits(target,currentSeconds:4)
                let card=target.actions(seconds:n).contains { a in
                    guard case .stream(let name,let duration,_,_)=a else {return false}
                    return name=="A" && duration==n && SD200Operation(a) == .single
                }
                precondition(allowed==(both || card))
                streamCount+=1
            }
        }
        first.store(false,.segments(.sixteen,.quarter))
        guard let made=model.planOffer,!made.ready,let editor=model.planEditor("A") else {throw SD200Plan.changed}
        precondition(made.state == .offline)
        let earlier=model.devices.jump
        first.reveal()
        precondition(model.devices.jump==earlier)
        editor.reveal()
        precondition(model.devices.jump?.place == .held)
        first.store(true,.stream(150))
        precondition(model.planOffer==made && !model.usePlan(made))
        model.focusDevice(2,input:1)
        editor.store(true,.stream(20))
        precondition(model.planOffer==made && model.devices.segmentsA==original)
        precondition(!model.sdDisconnected && !model.armed && model.sdTransfer==nil)
        // Termination of a DEXT need not remove the two PCI cards.
        model.applyDeviceRead(.init(.interrupted),explicit:true)
        precondition(model.planOffer==nil && model.devices.heldPlan==made.plan)
        for status in [bare,cold] {
            await model.refreshDevices(using:F.feed(status))
            precondition(model.planOffer?.plan==made.plan && model.planOffer?.ready==false)
        }
        precondition(model.planOffer?.state == .cold)
        await model.refreshDevices(using:F.feed(F.status(F.beforeTrim())))
        guard case .setup(.trim("A"))=model.planOffer?.state else {throw ScopeError("Wrong setup prerequisite")}
        await model.refreshDevices(using:F.feed(ready))
        guard let active=model.planOffer,active.ready,active.plan==made.plan else {throw ScopeError("Lost 16 segments")}
        precondition(!model.usePlan(made,discard:true))
        model.sdDisconnected=true
        model.confirmSingle=true
        model.devices.pair.shared=true
        model.devices.edgeA.load0=true
        model.devices.segmentsA.deadline = .long
        model.devices.scanning=true
        precondition(model.planOffer?.state == .busy && !model.usePlan(active))
        model.devices.scanning=false
        precondition(model.usePlan(active) && !model.usePlan(active))
        precondition(model.devices.preferred == .hardware && model.devices.selectedCard=="A")
        precondition(model.devices.segmentsA==DeskSegmentDraft(depth:.sixteen,origin:.quarter))
        precondition(!model.devices.pair.shared && !model.devices.edgeA.load0)
        precondition(!model.sdDisconnected && !model.confirmSingle && !model.armed && model.sdTransfer==nil)

        for (both,size) in [(true,DeskRecordingSize.segments(.eight,.threeQuarters)),
                            (false,.stream(4)),(true,.stream(150))] {
            let desk=DeskModel(streamLibrary:nil)
            await desk.refreshDevices(using:F.feed(cold))
            guard let slot=desk.planEditor("A") else {throw ScopeError("Missing cold editor")}
            slot.store(both,size)
            await desk.refreshDevices(using:F.feed(ready))
            guard let offer=desk.planOffer,offer.ready,desk.usePlan(offer) else {throw SD200Plan.changed}
            switch size {
            case .segments(let n,let p):
                precondition(desk.devices.preferred == .sharedInput)
                precondition(desk.devices.segmentsAB==DeskSegmentDraft(depth:n,origin:p))
            case .stream(let seconds):
                let stream=desk.streamPlan(target)
                precondition(stream?.both==both && stream?.seconds==seconds)
            }
            precondition(!desk.sdDisconnected && !desk.devices.pair.shared && desk.sdTransfer==nil)
        }

        let swapped=F.status([bridge,F.card(2,entry:55),b])
        for nodes in [swapped,F.status([bridge,a]),F.status([bridge,F.card(2,inputs:4),b])] {
            let desk=DeskModel(streamLibrary:nil)
            await desk.refreshDevices(using:F.feed(old))
            guard let editor=desk.planEditor("A") else {throw ScopeError("Missing offline editor")}
            editor.store(true,.stream(20))
            await desk.refreshDevices(using:F.feed(nodes))
            precondition(desk.devices.heldPlan==nil && desk.planOffer==nil)
            editor.store(true,.stream(20))
            precondition(desk.devices.heldPlan==nil)
        }
        let desk=DeskModel(streamLibrary:nil)
        await desk.refreshDevices(using:F.feed(old))
        desk.focusDevice(2,input:1)
        guard let slot=desk.planEditor("B") else {throw ScopeError("Missing B planner")}
        slot.store(false,.segments(.four,.half))
        await desk.refreshDevices(using:F.feed(ready))
        guard let held=desk.planOffer else {throw ScopeError("Lost B planner")}
        precondition(held.state == .finishA && held.plan.cards=="B" && !desk.usePlan(held))
        guard let preset=TomicFrontPreset(snapshot:ready.cards[0].probe),
              let key=(0..<1024).lazy.compactMap({SenseChoice(key:$0,preset:preset,version:F.version)}).first
        else {throw ScopeError("No edge preset")}
        let row=InputReport.publication(key,0,81,InputDeadline.standard.us,0)
        let next=F.card(2,fields:ready.cards[0].probe.merging(row){_,new in new})
        await desk.refreshDevices(using:F.feed(F.status([bridge,next,F.prepared(front:true)[2]])))
        guard let offer=desk.planOffer,offer.ready,offer.plan==held.plan,
              !desk.usePlan(held,discard:true),desk.usePlan(offer) else {throw ScopeError("B never became available")}
        precondition(desk.devices.selectedCard=="B" && desk.devices.segmentsA==DeskSegmentDraft())
        precondition(desk.devices.segmentsB==DeskSegmentDraft(depth:.four,origin:.half))
        precondition(!desk.sdDisconnected && !desk.armed && desk.sdTransfer==nil)
        await desk.refreshDevices(using:F.feed(old))
        desk.focusDevice(1)
        let current=desk.planEditor("A")
        current?.store(true,.stream(20))
        guard let pending=desk.planOffer,desk.usePlan(pending,discard:true),desk.planOffer==nil,
              let again=desk.planEditor("A") else {throw ScopeError("Discard failed")}
        again.store(true,.stream(20))
        precondition(desk.planOffer?.plan != pending.plan && !desk.usePlan(pending,discard:true))
        desk.disconnectDevices()
        precondition(desk.devices.heldPlan==nil)
        print("Held plan:",segmentCount,"segment combinations,",streamCount,"durations, A-before-B, rebind, discard and stale rejection")
    }
}
