import Foundation

@main enum FleetBufferTests {
    static func assertRejected<T>(_ body:() throws->T,line:UInt=#line) {
        do {_=try body();fatalError("Unexpected Buffer acceptance at \(line)")} catch {}
    }
    static func main() throws {
        if (3...4).contains(CommandLine.arguments.count),CommandLine.arguments[1]=="--paired-tone" {
            let output=CommandLine.arguments.dropFirst(3).first.map {URL(fileURLWithPath:$0)}
            try FleetToneTests.paired(URL(fileURLWithPath:CommandLine.arguments[2]),spectralCheck:output)
            return
        }
        try FleetToneTests.analytic()
        let root=URL(fileURLWithPath:CommandLine.arguments[1])
        try FleetJointTests.run(root)
        for analog in [false,true] {
            let tag=analog ? "edge":"local"
            let fixture=try FullRecordInput(root.appendingPathComponent(tag+".bin"))
            var cursor=0
            let head=try fixture.read(16*8+28672+16*8+16*8+PXIeAnalogBytes+64*8)
            func words(_ n:Int) -> [UInt64] {
                defer {cursor+=n*8}
                return FullAnalogAudit.words(head,cursor,n)
            }
            let table=try CalibrationReport(card:"A",entry:456,meta:words(16)) {_,n in words(n/8)}
            let p=TomicProfile(table,card:"A",registryID:table.registryID)!
            let trim=try TomicTrimReport(profile:p,meta:words(16))
            let preset=TomicFrontPreset(rangeMV:1000,bandMHz:20)!
            let front=try AnalogReport(test:.front,profile:p.qualified(preset)!,meta:words(16),words:words(PXIeAnalogBytes/8))
            let receipt=words(64)
            precondition(cursor==head.count)
            let id=FleetBinding(switchID:77,controller:78,port:9,registryID:456,serviceID:273,bdf:"35:0:0")
            var plan=FleetPlan(id:UUID(),name:tag,members:[.init(id:id)],buffer:.init(segments:2,analog:analog))
            if analog {plan.members[0].edge=FleetPlan.Edge(input:1,rising:false)}
            let config=StreamFrontPlan(binding:273,table:table,trim:trim,front:front)
            let source=FleetBuffer.Witness(id:id,planID:plan.id,front:config,receipt:receipt,round:1)
            let session=try ModuleCapture(plan,id:id,config:config,round:1)
            var unmapped=false,last=[UInt64](),index=0
            let result=try session.receive(transfer:{command,sequence,n in
                switch command {
                case PXIeManualBegin,PXIeInputBegin:
                    precondition((command==PXIeInputBegin)==analog && sequence==session.request && !unmapped)
                    var data=receipt.withUnsafeBytes {Data($0)}
                    data.append(Data(count:n-data.count))
                    return (Array(receipt.prefix(16)),data)
                case PXIeManualPage,PXIeInputPage:
                    index+=1
                    precondition(sequence==UInt64(index) && !unmapped)
                    let data=try fixture.read(n)
                    last=FullAnalogAudit.words(data,0,16)
                    return (last,data)
                case PXIeManualCommit,PXIeInputCommit:
                    precondition(unmapped && sequence==UInt64(index+1) && last[9]==1)
                    last[9]=2
                    return (last,Data())
                case PXIeManualQuery,PXIeInputQuery:
                    precondition(unmapped && sequence==nil && last[9]==2)
                    return (Array(receipt.prefix(16)),Data())
                default:fatalError("Unexpected selector")
                }
            },unmap:{precondition(!unmapped);unmapped=true})
            guard let track=result.track else {fatalError("Expected data")}
            precondition(track.report.pages>0 && track.retained.count==2 && track.byteCount<plan.reservedBytes)
            let item=try FleetBuffer(plan:plan,tracks:[track])
            let url=root.appendingPathComponent(tag+".pxgroup")
            try item.export(url)
            assertRejected {try item.export(url)}
            assertRejected {try SD200LiveRecording.openGroup(url)}
            guard case .buffer(let replay)=try FleetArchive.open(url) else {fatalError("Wrong archive type")}
            precondition(replay.tracks[0].report==track.report && replay.plan==plan && replay.missing.isEmpty)
            let auto=try FleetBuffer.Compensation(replay.tracks[0],segment:1)
            assertRejected {try FleetBuffer.Compensation(track,segment:2)}
            assertRejected {try replay.frame(id,segment:0,page:1,compensation:auto)}
            let first=try replay.frame(id,segment:1,page:1,compensation:auto)
            let end=try replay.frame(id,segment:1,page:FullAnalogFile.pages,compensation:auto)
            let margin=auto.mode==nil ? 0:2*InterleaveDSP.radius
            precondition(first.first==margin && end.first+end.count==2*FullAnalogRecord.groups-margin)
            precondition(first.metadata.details["bufferInterleaveView"]==auto.mode?.rawValue)
            let export=root.appendingPathComponent(tag+"-compensated.csv")
            try first.csv().write(to:export,options:.withoutOverwriting)
            let roundTrip=try ScopeFrame.exportedCSV(export,header:ScopeFrame.csvHeader(export),
                                                     first:0,limit:first.count,raw:false)
            precondition(first.values==roundTrip.values && roundTrip.nominalClock)
            if !analog {
                precondition(auto.view.channel(0) != nil)
                assertRejected {try ScopeFrame.exportedCSV(export,header:ScopeFrame.csvHeader(export),
                                                          first:0,limit:first.count,raw:true)}
                let source=FleetDeskew.Source.buffer(replay,1,module:id)
                let inputs=[id:0],hz=156.25e6
                assertRejected {try FleetDeskew(.buffer(replay,1),inputs:inputs,toneHz:hz)}
                assertRejected {try FleetDeskew(source,inputs:inputs)}
                assertRejected {try FleetDeskew(source,inputs:[id:1],toneHz:hz)}
                let fit=try FleetDeskew(source,inputs:inputs,toneHz:hz).checkingSegments()
                guard let tone=fit.lanes.first?.tone else {throw SD200Plan.changed}
                precondition(fit.lanes.count==1 && fit.series?.first?.consistent==true)
                precondition(abs(tone.pair.skewPS-20)<2 && abs(tone.pair.oddOverEven-1.08)<0.005)
                let original=try source.original(inputs,page:0,periodic:true)
                let view=try fit.aligned([id],page:0)
                precondition(original.values != view.values && view.channels==["P9Pair01"])
                precondition(view.metadata.details["moduleGroupView"]=="module-interleave")
                precondition(view.metadata.details["commonStart"]==nil && !view.source.contains("PXI_Trig0"))
                let csv=root.appendingPathComponent("independent.csv")
                try view.csv().write(to:csv,options:.withoutOverwriting)
                let header=try ScopeFrame.csvHeader(csv)
                let imported=try ScopeFrame.exportedCSV(csv,header:header,first:0,limit:view.count,raw:false)
                precondition(imported.values==view.values && imported.nominalClock)
                let exported=try fit.export(root.appendingPathComponent("solo.pxalign"))
                precondition(exported.format=="ScopeDesk module interleave 1" && exported.files.count==1)
                print("Solo P9.01 · 156.25 MHz, ADC skew \(tone.pair.skewPS) ps, ratio \(tone.pair.oddOverEven)")
            }
            for segment in 0...1 {
                for page in [1,FullAnalogFile.referencePage,FullAnalogFile.pages] {
                    let preview=try replay.frame(id,segment:segment,page:page)
                    precondition(preview.metadata.record==segment+1 && preview.intervalS==4e-10)
                    for j in 0...3 {
                        let k=preview.first*4+j*2
                        let v=track.retained[segment].withUnsafeBytes {$0.loadUnaligned(fromByteOffset:k,as:Int16.self)}
                        precondition(preview.values[preview.channels[j/2]]![j%2]==Double(Int16(littleEndian:v)>>6))
                    }
                }
            }
            var bad=plan
            bad.buffer?.segments=4
            assertRejected {try source.audit(bad,replay:true)}
            bad.buffer?.segments=2
            bad.buffer?.analog.toggle()
            assertRejected {try source.audit(bad,replay:true)}
            let path=url.appendingPathComponent("P9.dma")
            let f=try FileHandle(forUpdating:path)
            try f.seek(toOffset:99)
            let b=try f.read(upToCount:1)!
            try f.seek(toOffset:99)
            try f.write(contentsOf:Data([b[0]^1]))
            try f.close()
            assertRejected {try FleetArchive.open(url)}
            print("Fleet Buffer \(tag): \(track.report.pages) pages, \(track.report.physicalReads) reads, two segments, archive, lanes and damaged payload rejection passed")
        }
    }
}
