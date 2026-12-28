import AppKit
import CryptoKit
import SwiftUI

extension SD200HardwarePlot {
    static func streamPlot(_ args:[String]) throws {
        let plans=try streamPlanFixtures(URL(fileURLWithPath:args[2]))
        let dir=args.count>3 && args[3] != "-" ? URL(fileURLWithPath:args[3],isDirectory:true):nil
        let n=PXIeStreamBlockBytes/8
        precondition(n==3840)
        typealias Monitor=SD200StreamMonitor
        // Compare both rendered sizes in a fixed color space. PNG metadata
        // and the encoder's compression choices are not part of the view.
        func pixels(_ image:CGImage) throws -> SHA256.Digest {
            let width=image.width,height=image.height
            var rgba=Data(count:width*height*4)
            try rgba.withUnsafeMutableBytes { (bytes:UnsafeMutableRawBufferPointer) in
                guard let color=CGColorSpace(name:CGColorSpace.sRGB),
                      let context=CGContext(data:bytes.baseAddress,width:width,height:height,
                        bitsPerComponent:8,bytesPerRow:width*4,space:color,
                        bitmapInfo:CGImageAlphaInfo.premultipliedLast.rawValue) else {
                    throw ScopeError("Cannot compare SwiftUI preview pixels")
                }
                context.draw(image,in:CGRect(x:0,y:0,width:width,height:height))
            }
            return SHA256.hash(data:rgba)
        }
        func draw(_ monitor:Monitor,_ name:String,mv:Bool,fit:Bool=false,inputs:Bool=false) throws -> [SHA256.Digest] {
            let displays=monitor.display()
            // Exercise the same @AppStorage preference as the real preview,
            // with a registration default scoped to this test rendering.
            let store=UserDefaults(suiteName:"ScopeDesk.PlotTest."+UUID().uuidString)!
            let unit:TriggerScale.Unit=mv ? .millivolts:.fullScale
            store.register(defaults:[TriggerScale.Unit.key:unit.rawValue])
            let canvas=SD200WindowSnapshot(displays:displays,waiting:false,fit:.constant(fit),showInputs:.constant(inputs))
                .defaultAppStorage(store)
                .frame(width:272).padding(14).background(DeskColor.panel)
                .environment(\.colorScheme,.dark)
            let renderer=ImageRenderer(content:canvas)
            renderer.scale=2
            guard let cg=renderer.cgImage,cg.width==600,cg.height>320,
                  let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]),
                  png.count>7000 else {throw ScopeError("Empty stream window")}
            let wide=SD200WindowSnapshot(displays:displays,waiting:false,
                                         fit:.constant(fit),showInputs:.constant(inputs),expanded:true)
                .defaultAppStorage(store)
                .frame(width:1020).padding(20).background(DeskColor.panel)
                .environment(\.colorScheme,.dark)
            let image=ImageRenderer(content:wide)
            image.scale=2
            guard let panel=image.cgImage,panel.width==2120,panel.height>500,
                  let large=NSBitmapImageRep(cgImage:panel).representation(using:.png,properties:[:]),
                  large.count>10000 else {throw ScopeError("Empty full-width preview")}
            if let dir {
                try png.write(to:dir.appendingPathComponent(name+".png"),options:.withoutOverwriting)
                try large.write(to:dir.appendingPathComponent("wide-"+name+".png"),options:.withoutOverwriting)
            }
            return try [pixels(cg),pixels(panel)]
        }
        // Four independent columns, with both rails in L2 and a DC value
        // in L3. Mark overlap bytes with impossible ADC alignment.
        let columns=[(0..<n).map{$0%1024-512},(0..<n).map{$0%37-17},
                     (0..<n).map{$0%2==0 ? -512:511},[Int](repeating:127,count:n)]
        var data=Data(repeating:255,count:PXIeStreamWindowBytes)
        data.withUnsafeMutableBytes { (buf:UnsafeMutableRawBufferPointer) in
            for i in 0..<n {
                for j in 0..<4 {buf.storeBytes(of:Int16(columns[j][i]<<6).littleEndian,
                                              toByteOffset:i*8+j*2,as:Int16.self)}
            }
        }
        func push(_ monitor:Monitor,_ card:String,_ seconds:Int,_ index:Int,_ value:Data) {
            monitor.push(.init(name:card,index:index,target:RingReport.logicalLimit(seconds),
                               divisor:RingReport.divider(seconds),bytes:value))
        }
        func check(_ r:Monitor.Reading,_ lane:Int,_ scale:CenteredLevels.Scale?=nil,paired:Bool=false) {
            let raw=paired ? columns[lane]+columns[lane+2]:columns[lane]
            let gain=scale?.mvPerCode ?? 1,zero=scale?.zeroMV ?? 0
            let levels=raw.map { Double($0)*gain+zero }
            let mean=levels.reduce(0,+)/Double(raw.count)
            let ac=sqrt(levels.reduce(0){ $0+($1-mean)*($1-mean) }/Double(raw.count))
            let rms=sqrt(levels.reduce(0){ $0+$1*$1 }/Double(raw.count))
            precondition(r.low==levels.min() && r.high==levels.max() && r.column==lane)
            precondition(abs(r.mean-mean)<1e-7 && abs(r.acRMS-ac)<1e-7 && abs(r.rms-rms)<1e-7)
            precondition(abs(r.high-r.low-r.peakToPeak)<1e-7)
            precondition(r.atMinRail==raw.filter{$0 == -512}.count && r.atMaxRail==raw.filter{$0==511}.count)
        }
        var compared=0
        func verifyInputs(_ d:Monitor.Display,_ plan:StreamPreviewScale?=nil) {
            guard let pair=d.inputs else {preconditionFailure("Expected paired inputs")}
            precondition(pair.codes.count==2 && (pair.estimates != nil)==(plan != nil))
            precondition(d.inputBins(-1).isEmpty && d.inputBins(2).isEmpty)
            for lane in 0...1 {
                check(pair.codes[lane],lane,paired:true)
                if let plan {check(pair.estimates![lane],lane,plan.scales[lane],paired:true)}
                for expanded in [false,true] {
                    let bins=d.inputBins(lane,expanded:expanded)
                    let width=expanded ? 4:30
                    precondition(bins.count==(expanded ? 960:128) && bins.count*width==n)
                    let first=d.window.bins(lane,expanded:expanded)
                    let second=d.window.bins(lane+2,expanded:expanded)
                    for (i,bin) in bins.enumerated() {
                        let range=i*width..<(i+1)*width
                        let a=columns[lane][range],b=columns[lane+2][range]
                        precondition(first[i].low==a.min() && first[i].high==a.max())
                        precondition(second[i].low==b.min() && second[i].high==b.max())
                        let raw=a+b
                        precondition(bin.high==raw.max() && bin.low==raw.min())
                    }
                }
            }
            compared+=1
        }
        var switched=0,denied=0
        func divided(_ v:StreamPreviewScale,_ seconds:Int,_ round:Int) throws {
            let div=RingReport.divider(seconds),count=RingReport.logicalLimit(seconds)
            let id=UInt64(v.registryID.dropFirst(2),radix:16)!
            var proof=PXIeRingLiveClock()
            proof.api=UInt64(PXIeStampAPI); proof.registry=id
            proof.limit=UInt32(count); proof.divisor=UInt32(div)
            proof.method=UInt32(RingReport.selector(seconds)); proof.round=UInt32(round)
            proof.frontKey=UInt32(v.frontKey)
            proof.centers=UInt32(v.scales[0].offsetDAC | (v.scales[1].offsetDAC<<16))
            proof.steps=15; proof.ratio=0x02000000 | proof.divisor
            proof.source=4; proof.normalADC=1
            let card=v.card
            func deliver(_ m:Monitor,_ n:Int,_ clock:PXIeRingLiveClock?) -> Monitor.Display {
                m.push(.init(name:card,index:n,target:count,divisor:div,bytes:data,
                             previewClock:clock.map(StreamPreviewClock.init)))
                return m.display()[0]
            }
            let m=Monitor(.stream(card,seconds,round,"front"))!
            m.useScales([v])
            let first=deliver(m,0,proof)
            precondition(first.estimates?.count==4 && first.tableSHA256==v.tableSHA256)
            for j in 0..<4 {
                check(first.codes[j],j)
                check(first.estimates![j],j,v.scales[j%2])
            }
            verifyInputs(first,v)
            if switched==0 {
                let x=try draw(m,"dual-clock",mv:true)
                let y=try draw(m,"dual-clock-inputs",mv:true,inputs:true)
                precondition(x[0] != y[0] && x[1] != y[1], "Valid two-input clock must change both previews")
            }
            switched+=1
            var index=0
            func invalid(_ patch:(inout PXIeRingLiveClock)->Void) {
                var q=proof
                patch(&q)
                index+=1
                let raw=deliver(m,index,q)
                precondition(raw.estimates==nil && raw.tableSHA256==nil && raw.window.index==index)
                precondition(raw.inputs==nil && raw.inputBins(0).isEmpty)
                denied+=1
            }
            invalid { $0.api-=1 }
            invalid { $0.registry+=1 }
            invalid { $0.method+=1 }
            invalid { $0.limit-=1 }
            invalid { $0.divisor+=1 }
            invalid { $0.round=UInt32(round==1 ? 2:1) }
            invalid { $0.frontKey ^= 1<<17 }
            invalid { $0.centers ^= 1 }
            invalid { $0.centers ^= 1<<16 }
            invalid { $0.source=3 }
            invalid { $0.steps=7 }
            invalid { $0.steps=31 }
            invalid { $0.ratio=$0.divisor }
            invalid { $0.normalADC=0 }
            let missing=deliver(m,index+1,nil)
            precondition(missing.estimates==nil && missing.inputs==nil)
            if switched==1 {
                let x=try draw(m,"missing-clock",mv:true)
                let y=try draw(m,"missing-clock-inputs",mv:true,inputs:true)
                guard x==y else {
                    throw ScopeError("Missing live clock changed preview. Compact equal \(x[0]==y[0]), wide equal \(x[1]==y[1])")
                }
            }
            let restored=deliver(m,count-1,proof)
            precondition(restored.estimates==first.estimates)
            verifyInputs(restored,v)
            for prior in ["step","wait","depth"] {
                let raw=Monitor(.stream(card,seconds,round,prior))!
                raw.useScales([v])
                let wrong=deliver(raw,0,proof)
                precondition(wrong.estimates==nil && wrong.inputs==nil)
            }
        }
        let values=try plans.enumerated().map { i,p -> StreamPreviewScale in
            func scale(_ card:String,_ id:String,_ binding:UInt64)->StreamPreviewScale? {
                StreamPreviewScale(p,.zero,card:card,registryID:id,binding:binding)
            }
            let card=p.table.card,id=p.table.registryID
            guard let v=scale(card,id,p.binding) else {throw ScopeError("No preview scale \(i)")}
            precondition(scale(card=="A" ? "B":"A",id,p.binding)==nil)
            precondition(scale(card,id+"1",p.binding)==nil && scale(card,id,p.binding+1)==nil)
            precondition(v.scales.count==2 && v.tableSHA256==p.table.sha256)
            for duration in RingReport.durations {
                let m=Monitor(.stream(card,duration,1,"front"))!
                precondition(m.display().isEmpty)
                m.useScales([v])
                let index=RingReport.logicalLimit(duration)-1
                if RingReport.wraps(duration) {
                    // Extra PCI reads at rollover are never display points.
                    let physical=RingReport.limit(duration)
                    precondition(physical==index+(duration==45 ? 4:16))
                    m.push(.init(name:card,index:physical-1,target:physical,divisor:RingReport.divider(duration),bytes:data))
                    precondition(m.display().isEmpty)
                }
                push(m,card,duration,index,data)
                let s=m.display()
                if [1,2,12,8,60,16,120,40,300].contains(duration) {
                    try divided(v,duration,i==12 ? 16:i+1)
                }
                let enabled=[750,1250,6250].contains(RingReport.divider(duration))
                precondition(s.count==1 && s[0].window.index==index && s[0].tableSHA256==(enabled ? v.tableSHA256:nil))
                precondition((s[0].estimates != nil)==enabled)
                if enabled {verifyInputs(s[0],v)}
                else {precondition(s[0].inputs==nil && s[0].inputBins(0).isEmpty)}
                precondition(abs(s[0].nominalMS-Double(n*RingReport.divider(duration))/1_250_000)<1e-10)
                for j in 0..<4 {
                    check(s[0].codes[j],j)
                    if enabled {check(s[0].estimates![j],j,v.scales[j%2])}
                }
            }
            return v
        }
        precondition(switched==13*9 && denied==14*switched)
        print("SD200 divided live preview:",switched,"clock and front-end matches,",denied,"raw fallbacks")
        for t in RingReport.duoDurations {
            let m=Monitor(.duo,duoSeconds:t,conditionedDuo:true)!
            m.useScales([values[11],values[12]])
            push(m,"A",t,0,data)
            precondition(m.display().isEmpty)
            push(m,"B",t,0,data)
            let list=m.display()
            precondition(list.count==2)
            for i in 0...1 {
                if [750,1250,6250].contains(RingReport.divider(t)) {
                    verifyInputs(list[i],values[i+11])
                    for j in 0..<4 {check(list[i].estimates![j],j,values[i+11].scales[j%2])}
                } else {
                    precondition(list[i].estimates==nil && list[i].tableSHA256==nil && list[i].inputs==nil)
                }
            }
            if t==4 {
                let on=try draw(m,"fixture-mv",mv:true),off=try draw(m,"fixture-raw",mv:false)
                let scaled=try draw(m,"fixture-fit",mv:false,fit:true)
                precondition(on != off && scaled != off)
                let paired=try draw(m,"fixture-mv-inputs",mv:true,inputs:true)
                let adc=try draw(m,"fixture-code-inputs",mv:false,inputs:true)
                precondition(paired != on && paired != adc && adc != off)
            }
            var bad=data
            bad[PXIeStreamBlockBytes-2] |= 1
            push(m,"A",t,1,bad)
            precondition(m.display().first?.window.index==0)
            push(m,"B",t,1,data)
            precondition(m.display().isEmpty)
            push(m,"A",t,2,data)
            push(m,"B",t,2,data)
            precondition(m.display().first?.window.index==2)
        }
        for wrong in [[],[values[11]],[values[12],values[11]],[values[11],values[11]]] {
            let m=Monitor(.duo,duoSeconds:4,conditionedDuo:true)!
            m.useScales(wrong)
            m.useScales([values[11],values[12]])
            push(m,"A",4,0,data)
            push(m,"B",4,0,data)
            precondition(m.display().count==2 && m.display().allSatisfy{$0.estimates==nil})
            for item in m.display() {verifyInputs(item)}
        }
        let unqualified=Monitor(.duo)!
        unqualified.useScales([values[11],values[12]])
        push(unqualified,"A",8,0,data)
        push(unqualified,"B",8,0,data)
        precondition(unqualified.display().allSatisfy{$0.estimates==nil})
        let raw=Monitor(.stream("A",4,1,"front"))!
        push(raw,"A",4,0,data)
        raw.useScales([values[1]])
        precondition(raw.display()[0].estimates==nil && RingCodeLevels.preview(Data(data.dropFirst()))==nil)
        verifyInputs(raw.display()[0])
        var invalidOverlap=data
        invalidOverlap[PXIeStreamBlockBytes-1] &= 0
        invalidOverlap[PXIeStreamBlockBytes-2] |= 1
        push(raw,"A",4,1,invalidOverlap)
        precondition(raw.display().isEmpty)
        print("SD200 two-input preview:",compared,"paired comparisons,",compared*2*(128+960),"bin checks")
        print("SD200 live preview: \(plans.count) plans, \(RingReport.durations.count) durations, \(RingReport.duoDurations.count) pairs, rails, overlap, timing and refusal checks")
        for path in args.dropFirst(4) {
            let url=URL(fileURLWithPath:path)
            let files:[RingFile],m:Monitor
            if url.pathExtension=="pxduo" {
                let duo=try DuoRecording.open(url)
                files=[duo.a,duo.b]
                m=Monitor(.duo,duoSeconds:duo.index.duration,conditionedDuo:duo.index.fronts != nil)!
            } else {
                let f=try RingFile.open(url)
                files=[f]
                m=Monitor(.stream(f.report.card,f.report.seconds,f.report.round,f.report.front==nil ? nil:"front"))!
            }
            let scales=try files.compactMap { f -> StreamPreviewScale? in
                let report=f.report
                guard report.front != nil,report.hasPairedColumns && !report.checkedInputClock else {return nil}
                let proof=try StreamLevels(f)
                let side=f.url.deletingLastPathComponent().appendingPathComponent(report.card+"-front.json")
                let plan=try JSONDecoder().decode(StreamFrontPlan.self,from:Data(contentsOf:side))
                let (_,settings)=try plan.archived(report)
                let v=StreamPreviewScale(plan,settings,card:report.card,registryID:report.registryID,binding:plan.binding)
                if plan.table.version != TomicFrontPreset.current {
                    precondition(v==nil)
                    return nil
                }
                guard let live=v else {throw SD200Plan.changed}
                precondition(live.scales==proof.scales && live.tableSHA256==proof.tableSHA256)
                return live
            }
            precondition(scales.isEmpty || scales.count==files.count)
            if !scales.isEmpty {m.useScales(scales)}
            let bytes=try files.map {try Data(contentsOf:$0.url,options:.mappedIfSafe)}
            var sum=Array(repeating:[Int64](repeating:0,count:4),count:files.count),squares=sum
            var lower=sum,upper=sum
            var digests=files.map {_ in SHA256()}
            var displayed=files.map {_ in 0}
            // Rebuild logical preview blocks from the audited physical
            // archive independently of the driver's live preview joiner.
            let windows=files[0].report.logicalWindows
            precondition(files.allSatisfy{$0.report.logicalWindows==windows})
            for i in 0..<windows {
                for (k,f) in files.enumerated() {
                    func physical(_ index:Int)->Data {
                        let start=16384+index*(PXIeRingWords*8+PXIeStreamWindowBytes+16)+PXIeRingWords*8
                        return bytes[k].subdata(in:start..<(start+PXIeStreamWindowBytes))
                    }
                    let block:Data
                    let absolute=i*30720,turns=absolute/268435456
                    let tail=268435456-absolute%268435456,first=i+3*turns
                    if f.report.circular && tail<30720 {
                        precondition(physical(first)==physical(first+1) && physical(first+2)==physical(first+3))
                        block=Data(physical(first+1).suffix(tail))+physical(first+3).prefix(30976-tail)
                    } else {
                        block=physical(first)
                    }
                    push(m,f.report.card,f.report.seconds,i,block)
                }
                let shots=m.display()
                precondition(shots.count==files.count)
                for (k,s) in shots.enumerated() {
                    precondition((s.estimates==nil)==scales.isEmpty && s.window.index==i)
                    // Archived windows cannot impersonate a live switched-clock receipt.
                    precondition((s.inputs != nil)==RingReport.hasTwoInputs(s.window.divisor))
                    if let inputs=s.inputs {
                        displayed[k]+=1
                        for j in 0...1 {
                            let a=s.codes[j],b=s.codes[j+2],p=inputs.codes[j]
                            precondition(p.low==min(a.low,b.low) && p.high==max(a.high,b.high))
                            precondition(p.atMinRail==a.atMinRail+b.atMinRail && p.atMaxRail==a.atMaxRail+b.atMaxRail)
                            let mean=(a.mean+b.mean)/2
                            let power=(a.rms*a.rms+b.rms*b.rms)/2
                            precondition(abs(p.mean-mean)<1e-9 && abs(p.rms*p.rms-power)<1e-9)
                            precondition(abs(p.acRMS*p.acRMS-(power-mean*mean))<1e-9)
                            // Recover exact integer sums from the visible values.
                            // Check the digest independently against the DMA file.
                            let samples=Double(n*2)
                            let words:[Int64]=[Int64(i),Int64(j),Int64(exactly:p.low)!,Int64(exactly:p.high)!,
                                Int64((p.mean*samples).rounded()),Int64((p.rms*p.rms*samples).rounded()),
                                Int64(p.atMinRail),Int64(p.atMaxRail)]
                            words.map { $0.littleEndian }.withUnsafeBytes { digests[k].update(bufferPointer:$0) }
                        }
                    }
                    if let mv=s.estimates {
                        let plan=scales[k]
                        precondition(s.tableSHA256==plan.tableSHA256 && plan.card==s.window.name)
                        for j in 0..<4 {
                            let table=plan.scales[j%2],value=mv[j],q=s.codes[j]
                            precondition(value.column==j && table.columns==[j%2,j%2+2])
                            precondition(abs(value.mean-(q.mean*table.mvPerCode+table.zeroMV))<1e-7)
                            precondition(abs(value.acRMS-q.acRMS*table.mvPerCode)<1e-7)
                            precondition(abs(value.rms-hypot(value.mean,value.acRMS))<1e-7)
                            precondition(value.atMinRail==q.atMinRail && value.atMaxRail==q.atMaxRail)
                        }
                    }
                    for r in s.codes {
                        let j=r.column
                        sum[k][j]+=Int64((r.mean*Double(n)).rounded())
                        squares[k][j]+=Int64((r.rms*r.rms*Double(n)).rounded())
                        lower[k][j]+=Int64(r.atMinRail)
                        upper[k][j]+=Int64(r.atMaxRail)
                    }
                }
                if i==windows-1 {
                    let label=url.deletingLastPathComponent().lastPathComponent+"-"+url.lastPathComponent
                    let normal=try draw(m,label,mv:true)
                    let fit=try draw(m,label+"-fit",mv:true,fit:true)
                    precondition(fit != normal)
                    let both=try draw(m,label+"-inputs",mv:true,fit:true,inputs:true)
                    precondition((both != fit)==shots.allSatisfy{$0.inputs != nil})
                }
            }
            for (k,f) in files.enumerated() {
                precondition(displayed[k]==0 || displayed[k]==windows)
                let hash=digests[k].finalize().map {String(format:"%02x",$0)}.joined()
                print("InputPreview",f.report.card,f.report.sha256,windows,displayed[k]==0 ? "unavailable":hash)
                if f.report.front != nil && f.report.hasPairedColumns {
                    let values=try StreamLevels(f)
                    precondition(values.lanes.map(\.input)==[0,1,0,1])
                    precondition(values.scales.map(\.columns)==[[0,2],[1,3]])
                    for r in values.lanes {
                        let j=r.column,scale=values.scales[j%2]
                        let mean=Double(sum[k][j])/Double(n*windows)
                        precondition(abs(mean*scale.mvPerCode+scale.zeroMV-r.meanMV)<1e-7)
                    }
                }
                for r in f.levels.lanes {
                    let j=r.column
                    precondition(sum[k][j]==r.sum && squares[k][j]==r.sumOfSquares)
                    precondition(lower[k][j]==r.atMinRail && upper[k][j]==r.atMaxRail)
                }
            }
            print(url.lastPathComponent,files.count*windows,"preview windows agree with archive",scales.count,"active tables")
        }
    }
}
