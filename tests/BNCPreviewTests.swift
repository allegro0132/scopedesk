import Foundation

/// Exercise the table boundary, request parser and both edges without a device.
@main enum BNCPreviewTests {
    static func fixture(_ card:String, broken:Bool=false) throws -> CalibrationReport {
        var data=Data(count:CalibrationReport.bytes)
        func put(_ i:Int,_ value:UInt32) {
            withUnsafeBytes(of:value.littleEndian) { data.replaceSubrange(i..<(i+4),with:$0) }
        }
        func real(_ i:Int,_ value:Float) { put(i,value.bitPattern) }
        put(8040,175)
        put(8044,75)
        real(644,9600.25)
        real(680,5350.125)
        put(720,47012)
        put(724,32767)
        for (i,j,k,m) in [(8796,10716,12636,31500),(8828,10748,12668,31550),(14400,15720,17040,31770)] {
            put(i,UInt32(m))
            real(j,i==14400 ? 11.125:6.0)
            real(k,-0.00021)
        }
        for i in [0,4] {
            put(8144+i,UInt32((card=="A" ? 2011:2048)+i))
            put(8176+i,UInt32((card=="A" ? 2022:2059)+i))
            real(8208+i,1555)
            real(8240+i,1542)
            real(8064+i,i==0 ? -1.38e-9:1.42e-9)
        }
        // Independent mode-4, 1 MΩ, 20 MHz, 1 Vpp entries for CH0/1.
        for i in 0...1 {
            real(440+152*i,4158.25)
            put(15092+132*i,31772)
            real(16412+132*i,1.01)
            real(17732+132*i,-0.00023)
            for base in [8128+8*i,8132+8*i] {
                put(base,2019)
                put(base+32,2031)
                real(base+64,1710)
                real(base+96,1754)
            }
        }
        if broken { real(8244,.nan) }
        let id:UInt64=card=="A" ? 456:457
        var meta:[UInt64]=[UInt64(PXIeStampAPI),id,0,0x500,UInt64(data.count),8,12500,7,63,0,0,0,0,0,0,0]
        for (i,r) in [(13,CalibrationReport.external),(15,CalibrationReport.internalTable)] {
            meta[i]=UInt64(data[r].reduce(UInt16(0)) { $0 &+ UInt16($1) })*65537
        }
        return try CalibrationReport(card:card,entry:id,meta:meta) { page,bytes in
            let start=(page-PXIeCalibrationFirst)*bytes
            var words=[UInt64](repeating:0,count:bytes/8)
            _=words.withUnsafeMutableBytes { data[start..<(start+bytes)].copyBytes(to:$0) }
            return words
        }
    }

    static func sweep(_ profile:TomicProfile, _ table:CalibrationReport) {
        let data=table.numeric!
        var count=0
        for z in [50,1000000] {
            let limit=z==50 ? 2500:5000
            for ac in [false,true] {
                for rise in [false,true] {
                    for width in [0,100] {
                        var rows=[TomicBNCPreview]()
                        let first=rise ? width-limit:-limit
                        let last=rise ? limit:limit-width
                        for n in first...last {
                            let request=TomicBNCRequest(card:profile.card,ohm:z,ac:ac,rising:rise,levelMV:n,widthMV:width)!
                            let view=TomicBNCPreview(request,profile:profile)!
                            var reference=PXIeTomicBNC()
                            let valid=data.withUnsafeBytes { (raw:UnsafeRawBufferPointer) in
                                pxieTomicTrigBNC(raw.bindMemory(to:UInt8.self).baseAddress,raw.count,UInt32(z),
                                    ac ? 1:0,rise ? 1:0,Int32(n),UInt32(width),&reference)
                            }
                            precondition(valid==1 && view.high.dac==reference.levels.highDAC &&
                                         view.low.dac==reference.levels.lowDAC)
                            rows.append(view)
                        }
                        func trip(_ v:TomicBNCPreview)->UInt32 {rise ? v.high.dac:v.low.dac}
                        let edges=Dictionary(grouping:rows,by:trip)
                        let pairs=Dictionary(grouping:rows) { ($0.high.dac<<16) | $0.low.dac }
                        for v in rows {
                            let e=edges[trip(v)]!,p=pairs[(v.high.dac<<16) | v.low.dac]!
                            let lo=e.first!.levelMV,hi=e.last!.levelMV
                            precondition(v.sameTripMV==[lo,hi] && hi-lo+1==e.count)
                            precondition(v.samePairMV==[p.first!.levelMV,p.last!.levelMV])
                            func compare(_ n:Int,_ next:TomicBNCPreview.Adjacent?) {
                                if n<first || n>last {precondition(next==nil);return}
                                let target=rows[n-first]
                                precondition(next?.levelMV==n && next?.tripDAC==trip(target))
                                precondition(next?.estimatedTripMV==target.estimatedTripMV && trip(target) != trip(v))
                            }
                            compare(lo-1,v.lower)
                            compare(hi+1,v.upper)
                            count+=1
                        }
                    }
                }
            }
        }
        precondition(count==119216)
        print("TRIG",profile.card,"checked",count,"whole-mV levels and both adjacent codes")
    }

    static func checkInputs(_ p:TomicProfile) {
        for i in 0...1 {
            for rise in [false,true] {
                var choice=TomicProfile.Choice(input:i,bandMHz:20,offsetV:0.1,rising:rise,levelV:0.04)
                let expected=choice.plan(p)
                let plain=TomicFilterPreview(.unfiltered,profile:p,input:choice)!
                precondition(plain.channel==i && plain.rising==rise && plain.routeRising==rise)
                precondition(plain.lowDAC==expected.lowDAC && plain.highDAC==expected.highDAC)
                precondition(plain.comparatorCenterV==expected.actualOffset && !plain.invertedScale)
                let high=TomicFilterPreview(.rejectHigh,profile:p,input:choice)!
                precondition(high.invertedScale && high.routeRising != rise && high.comparatorCenterV==plain.comparatorCenterV)
                precondition(high.highDAC != plain.highDAC && high.lowDAC != plain.lowDAC)
                let low=TomicFilterPreview(.rejectLow,profile:p,input:choice)!
                precondition(!low.invertedScale && low.routeRising==rise && low.comparatorCenterV==0)
                choice.ac=true
                precondition(TomicFilterPreview(.rejectLow,profile:p,input:choice)==low)
                choice.levelV=0.55
                precondition(TomicFilterPreview(.unfiltered,profile:p,input:choice) != nil)
                precondition(TomicFilterPreview(.rejectLow,profile:p,input:choice)==nil)
                choice.levelV=0.04
                choice.input=2
                precondition(TomicFilterPreview(.unfiltered,profile:p,input:choice)==nil)
            }
        }
    }

    static func main() throws {
        var examples=[TomicBNCPreview]()
        for card in ["A","B"] {
            let table=try fixture(card)
            let profile=TomicProfile(table,card:card,registryID:table.registryID)!
            sweep(profile,table)
            checkInputs(profile)
            let raw=try JSONEncoder().encode(table)
            let other=card=="A" ? "B":"A"
            let wrong=TomicBNCRequest(arguments:[other,"50","ac","rising","40"])!
            precondition(TomicBNCPreview(wrong,profile:profile)==nil)
            precondition(TomicFilterPreview(.rejectHigh,profile:profile,bnc:wrong)==nil)
            precondition((try? TomicBNCPreview.archived(raw,request:wrong))==nil)
            for ohm in [50,1000000] {
                for ac in [false,true] {
                    for rising in [false,true] {
                        let args=[card,String(ohm),ac ? "ac":"dc",rising ? "rising":"falling","40"]
                        let req=TomicBNCRequest(arguments:args)!
                        precondition(TomicBNCRequest(arguments:args+["auto"])==req)
                        let preview=TomicBNCPreview(req,profile:profile)!
                        let expanded=TomicBNCPreview(TomicBNCRequest(arguments:args+["500"])!,profile:profile)!
                        let base=TomicFilterPreview(.unfiltered,profile:profile,bnc:req)!
                        precondition(base.lowDAC==preview.low.dac && base.highDAC==preview.high.dac)
                        let explicit=TomicFilterPreview(.unfiltered,profile:profile,
                            bnc:TomicBNCRequest(arguments:args+["500"])!)!
                        precondition(explicit.lowDAC==expanded.low.dac && explicit.highDAC==expanded.high.dac)
                        let high=TomicFilterPreview(.rejectHigh,profile:profile,bnc:req)!
                        let low=TomicFilterPreview(.rejectLow,profile:profile,bnc:req)
                        precondition(high.channel==2 && high.invertedScale && high.routeRising==(ac ? rising:!rising))
                        precondition(high.lowDAC != base.lowDAC && high.highDAC != base.highDAC)
                        precondition((low==nil)==ac && (ac || low?.comparatorCenterV==0))
                        let saved=try TomicBNCPreview.archived(raw,request:req)
                        precondition(saved==preview && preview.tableSHA256==table.sha256)
                        precondition(preview.direction==args[3] && preview.coupling==args[2].uppercased())
                        precondition(preview.calibrationOffsets["mid"]==(ohm==50 ? (ac ? 8828:8796):14400))
                        precondition(preview.offsetADCCalibrationKey==3 && preview.slot==2)
                        precondition(preview.calibrationOffsets["delay"]==(rising ? 8068:8064))
                        precondition((preview.tableDelayNS>0)==rising)
                        precondition(preview.compensationDAC==(ohm==50 ? 32767:47012))
                        precondition(preview.low.estimatedMV<preview.high.estimatedMV)
                        precondition((preview.comparatorCenterV==0)==ac)
                        precondition(!preview.applied && !preview.captureAvailable && !preview.sampledInput)
                        precondition(!preview.externalSignalVerified && preview.defaultWidth && !expanded.defaultWidth)
                        precondition(preview.estimatedTripMV==(rising ? preview.high:preview.low).estimatedMV)
                        precondition(expanded.estimatedTripMV==preview.estimatedTripMV)
                        precondition(expanded.estimatedRearmMV != preview.estimatedRearmMV)
                        precondition(abs(preview.estimatedTripMV-40)<4)
                        examples.append(preview)
                    }
                }
            }
        }
        precondition(examples.count==16)
        for i in 0..<8 {precondition(examples[i].low.dac != examples[i+8].low.dac)}
        let broken=try JSONEncoder().encode(fixture("A",broken:true))
        let base=["A","50","dc","rising","0"]
        let req=TomicBNCRequest(arguments:base)!
        precondition((try? TomicBNCPreview.archived(broken,request:req))==nil)
        var corrupted=try JSONSerialization.jsonObject(with:JSONEncoder().encode(fixture("A"))) as! [String:Any]
        for key in ["sha256","numeric","pciRestored","expected","version","card"] {
            let original=corrupted.removeValue(forKey:key)!
            let payload=try JSONSerialization.data(withJSONObject:corrupted)
            precondition((try? TomicBNCPreview.archived(payload,request:req))==nil)
            corrupted[key]=original
        }
        for values in [[],base+["0"],base+["1","1"],base+["01"],base+["-1"],base+["2501"]] {
            precondition(TomicBNCRequest(arguments:values)==nil)
        }
        for (i,s) in [(0,"a"),(0,"AB"),(1,"1000"),(1,"050"),(2,"ac0"),(3,"up"),(4,"-0"),
                      (4,"1.5"),(4,"+2"),(4,"2501"),(4,"-2501"),(4,String(Int.max)),(4,String(Int.min))] {
            var invalid=base
            invalid[i]=s
            precondition(TomicBNCRequest(arguments:invalid)==nil)
        }
        print("TRIG preview: two verified tables, 16 profiles, 32 DAC pairs, stale and malformed requests rejected")
    }
}
