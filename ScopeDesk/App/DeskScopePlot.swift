#if PXIE_NATIVE_DESK && os(macOS)
import SwiftUI

extension ScopeInput {
    var color:Color {
        if card.port==2 || card.port==3 {
            return DeskColor.trace((card.port==2 ? "A":"B")+String(channel))
        }
        let hue=(0.071+Double(card.port)*0.61803399+Double(channel)*0.42).truncatingRemainder(dividingBy:1)
        return Color(hue:hue,saturation:0.55,brightness:1)
    }
}

struct DeskScopePlot:View {
    @ObservedObject var scope:DeskScopeGroup
    let members:[FleetBinding]
    let scene:()->ScopeScene?
    var running=false
    var rolling=false
    var extra:AnyView?
    @State private var sampler=ScopeSampler()
    @State private var snapshot=Snapshot()
    @State private var error:String?
    @State private var cursor:Double?
    @State private var pinnedTime:Double?
    @State private var drag:ScopeCamera?
    @State private var adjusting:ScopeInput?
    private static let left=93.0,right=12.0
    private let top=10.0,bottom=29.0

    private struct Snapshot {
        var full=ScopeSpan(lower:-1,upper:1)
        var window=ScopeSpan(lower:-1,upper:1)
        var minimum=1.0
        var lines=[ScopeInput:ScopeLine]()
        var timing=""
        var warning=false
        var stamps=[ScopeTrace.Stamp]()
    }
    private struct Work:Equatable {
        let members:[FleetBinding]
        let camera:ScopeCamera
        let running:Bool
    }
    private var inputs:[ScopeInput] {ScopeInput.list(members)}
    private var shown:[ScopeInput] {scope.layout.shown(inputs)}
    private var window:ScopeSpan {snapshot.window}
    private var point:Double? {pinnedTime ?? cursor.map(window.time)}
    private var marker:Double? {
        guard let time=point,time>=window.lower,time<=window.upper else {return nil}
        return window.position(time)
    }
    private var anchor:Double {
        if let marker {return marker}
        return rolling ? 1:min(1,max(0,window.position(0)))
    }

    private func zoom(_ factor:Double,at x:Double) {
        scope.layout.camera.zoom(factor,full:snapshot.full,anchor:x,minimum:snapshot.minimum)
    }
    private func position(_ x:CGFloat,_ width:CGFloat)->Double {
        (x-Self.left)/max(1,width-Self.left-Self.right)
    }
    private func move(_ amount:Double) {
        scope.layout.camera.pan(amount*window.width,full:snapshot.full,minimum:snapshot.minimum)
    }
    private func probe(_ key:ScopeInput)->Double {
        scope.layout.probe10.contains(key) && snapshot.lines[key]?.millivolts != false ? 10:1
    }
    private func gain(_ key:ScopeInput)->Double {scope.layout.gain[key] ?? 1}
    private func value(_ v:Double,key:ScopeInput)->String {
        let useMV=snapshot.lines[key]?.millivolts != false
        return useMV ? compact(v*probe(key)*0.001,"V",digits:4):String(format:"%.0f",v)+" "+L("code")
    }

    private func channel(_ key:ScopeInput)->some View {
        let on=shown.contains(key)
        return HStack(spacing:1) {
            Button {
                scope.layout.toggle(key,among:inputs)
            } label:{
                HStack(spacing:5) {
                    Image(systemName:on ? "checkmark.square.fill":"square")
                    Text(verbatim:key.name).font(mono(11,.semibold))
                }.padding(.horizontal,members.count>2 ? 3:6).frame(height:26).contentShape(Rectangle())
            }.disabled(on && shown.count==1).help(L("Show or hide {0}",key.name))
                .accessibilityIdentifier("scope.trace.\(key.card.port).\(key.channel)")
                .accessibilityValue(on ? L("Visible"):L("Hidden"))
            Button {adjusting=key} label:{
                Image(systemName:"chevron.down").font(.system(size:9,weight:.bold))
                    .frame(width:20,height:26).contentShape(Rectangle())
            }.help(L("Channel settings")).accessibilityLabel(key.name+" · "+L("Channel settings"))
        }.buttonStyle(.plain).foregroundStyle(on ? key.color:DeskColor.muted)
            .background(on ? key.color.opacity(0.10):DeskColor.raised,in:RoundedRectangle(cornerRadius:6))
            .contextMenu {actions(key)}
    }
    @ViewBuilder private func actions(_ key:ScopeInput)->some View {
        Button(L("Solo {0}",key.name)) {scope.layout.solo(key,among:inputs)}
        Button(L("Show all channels")) {scope.layout.hidden.subtract(inputs)}
        Button(L("Reset vertical scale")) {scope.layout.gain[key]=nil;scope.layout.offset[key]=nil}
    }
    private func settings(_ key:ScopeInput)->some View {
        let line=snapshot.lines[key]
        return VStack(alignment:.leading,spacing:12) {
            HStack {
                Text(verbatim:key.name).font(mono(14,.semibold)).foregroundStyle(key.color)
                Spacer()
                if let line {
                    Text(verbatim:line.lanes).font(mono(11)).foregroundStyle(DeskColor.muted)
                }
            }
            Picker(L("Vertical gain"),selection:Binding(get:{gain(key)},set:{scope.layout.gain[key]=$0})) {
                ForEach([0.25,0.5,1,2,4,8,16,32],id:\.self) {n in
                    Text(verbatim:String(format:"%g×",n)).tag(n)
                }
            }
            HStack {
                Text(L("Position"))
                Slider(value:Binding(get:{scope.layout.offset[key] ?? 0},set:{scope.layout.offset[key]=$0}),in:-0.48...0.48)
            }
            if line?.millivolts != false {
                Picker(L("Probe"),selection:Binding(get:{scope.layout.probe10.contains(key)},set:{
                    if $0 {scope.layout.probe10.insert(key)} else {scope.layout.probe10.remove(key)}
                })) {
                    Text(verbatim:"1×").tag(false)
                    Text(verbatim:"10×").tag(true)
                }.pickerStyle(.segmented)
                Text(L("Display only. Trigger levels refer to the BNC input."))
                    .font(.caption).foregroundStyle(DeskColor.muted).fixedSize(horizontal:false,vertical:true)
            }
            if let line {
                Text(verbatim:compact(1e9/line.clock.stepNS,"S/s")+"  ·  "+sampleCountText(line.clock.samples))
                    .font(mono(11))
            }
            Divider()
            actions(key)
        }.frame(width:244,alignment:.leading).padding(15)
    }

    private var tools:some View {
        HStack(spacing:12) {
            scopeChoiceRow(L("All channels"),id:"scope.traces.all") {
                HStack(spacing:members.count>2 ? 4:6) {ForEach(inputs) {key in channel(key)}}
            } choices:{
                Button(L("Show all channels")) {scope.layout.hidden.subtract(inputs)}
                Divider()
                ForEach(inputs) {key in
                    let on=shown.contains(key)
                    Toggle(isOn:Binding(get:{on},set:{
                        if $0 != on {scope.layout.toggle(key,among:inputs)}
                    })) {Text(verbatim:key.name)}
                        .disabled(on && shown.count==1)
                }
            }.frame(height:28)
            extra
            Picker(L("Channel layout"),selection:$scope.layout.overlay) {
                Image(systemName:"rectangle.split.1x2").tag(false).accessibilityLabel(L("Stacked"))
                Image(systemName:"square.on.square").tag(true).accessibilityLabel(L("Overlay"))
            }.labelsHidden().pickerStyle(.segmented).fixedSize()
                .help(L("Stacked or overlaid channels")).accessibilityIdentifier("scope.overlay")
            HStack(spacing:8) {
                Button {zoom(0.5,at:anchor)} label:{Image(systemName:"minus.magnifyingglass")}
                    .disabled(window.width>=snapshot.full.width).help(L("Zoom out"))
                Button {scope.layout.camera=ScopeCamera()} label:{Image(systemName:"arrow.left.and.right.square")}
                    .help(L("Fit all records")).accessibilityIdentifier("scope.fit")
                Button {zoom(2,at:anchor)} label:{Image(systemName:"plus.magnifyingglass")}
                    .disabled(window.width<=snapshot.minimum).help(L("Zoom in"))
            }.buttonStyle(.plain).font(.system(size:14,weight:.medium))
        }.padding(.horizontal,15).frame(height:43)
        .popover(item:$adjusting) {key in settings(key)}
    }

    private var legend:some View {
        HStack(spacing:9) {
            if let error {
                Image(systemName:"exclamationmark.triangle")
                Text(verbatim:error).lineLimit(1).help(error)
            } else {
                Text(verbatim:snapshot.timing).lineLimit(1)
                    .foregroundStyle(snapshot.warning ? DeskColor.amber:DeskColor.muted)
            }
            Spacer(minLength:0)
            if let point {
                Image(systemName:pinnedTime != nil ? "pin.fill":"scope")
                Text(verbatim:compact(point*1e-9,"s",digits:max(6,window.timeDigits+1))).font(mono(11,.semibold))
            }
            Text(verbatim:compact(window.width*1e-10,"s",digits:4)+"/div")
                .font(mono(11)).foregroundStyle(DeskColor.ink)
        }.font(.caption).foregroundStyle(error==nil ? DeskColor.accent:DeskColor.amber)
            .padding(.horizontal,15).frame(height:28)
    }

    private var hovered:some View {
        ScrollView(.horizontal,showsIndicators:false) {
            HStack(spacing:18) {
                ForEach(shown) {key in
                    let line=snapshot.lines[key]
                    HStack(spacing:5) {
                        Text(verbatim:key.name)
                        if let point,let band=line?.read(point) {
                            Text(verbatim:value(band.low,key:key)+(band.low==band.high ? "":" … "+value(band.high,key:key)))
                        } else if point != nil {
                            Text(verbatim:"—")
                        } else if let line {
                            Text(verbatim:compact(1e9/line.clock.stepNS,"S/s"))
                                .foregroundStyle(DeskColor.muted)
                            if line.corrected {Image(systemName:"checkmark.seal").help(L("Interleaved ADC correction"))}
                        } else {
                            Text(verbatim:"—")
                        }
                    }.foregroundStyle(key.color)
                }
            }.font(mono(11)).padding(.horizontal,15).frame(height:30)
        }.frame(height:30)
    }

    private func hover(_ x:Double?) {
        guard pinnedTime==nil else {return}
        cursor=x.flatMap {(0...1).contains($0) ? $0:nil}
    }
    private func trackpad(_ event:NSEvent,_ point:CGPoint,_ size:CGSize)->Bool {
        let x=position(point.x,size.width)
        switch event.type {
        case .smartMagnify:
            if scope.layout.camera.selected != nil {scope.layout.camera=ScopeCamera()}
            else {zoom(4,at:x)}
        case .magnify:zoom(max(0.1,1+event.magnification),at:x)
        case .scrollWheel:
            if abs(event.scrollingDeltaX)>abs(event.scrollingDeltaY) {
                move(-event.scrollingDeltaX/size.width)
            } else {zoom(exp2(event.scrollingDeltaY/(event.hasPreciseScrollingDeltas ? 110:8)),at:x)}
        default:return false
        }
        return true
    }

    private var graph:some View {
        GeometryReader {geometry in
            let width=geometry.size.width
            Canvas {context,size in render(&context,size)}
                .background(DeskColor.well)
                .overlay(PlotTrackpad(history:trackpad))
                .contentShape(Rectangle())
                .onContinuousHover {phase in
                    switch phase {
                    case .active(let p):hover(position(p.x,width))
                    case .ended:hover(nil)
                    }
                }
                .onTapGesture(count:2) {scope.layout.camera=ScopeCamera()}
                .onTapGesture {point in
                    if pinnedTime != nil {pinnedTime=nil;hover(nil)}
                    else {
                        hover(position(point.x,width))
                        pinnedTime=cursor.map(window.time)
                        cursor=nil
                    }
                }
                .gesture(DragGesture(minimumDistance:3).onChanged {g in
                    var base=drag ?? scope.layout.camera
                    if drag==nil {drag=base}
                    base.pan(-g.translation.width/max(1,width-Self.left-Self.right)*window.width,full:snapshot.full,minimum:snapshot.minimum)
                    scope.layout.camera=base
                }.onEnded {_ in drag=nil})
        }.accessibilityLabel(L("Group waveforms")).accessibilityIdentifier("scope.timeline")
    }

    var body:some View {
        VStack(spacing:0) {
            tools
            legend
            graph
            hovered
        }
        .task(id:Work(members:members,camera:scope.layout.camera,running:running)) {await refresh()}
    }
    @MainActor private func refresh()async {
        while !Task.isCancelled {
            do {
                if let request=scene(),!request.traces.isEmpty {
                    let full=request.full,view=scope.layout.camera.visible(full,minimum:request.minimum)
                    let ids=request.traces.map(\.stamp)
                    if snapshot.stamps != ids || snapshot.window != view || snapshot.timing != request.timing || snapshot.warning != request.warning || error != nil {
                        let data=try await sampler.read(request,window:view)
                        try Task.checkCancellation()
                        snapshot=Snapshot(full:full,window:view,minimum:request.minimum,lines:data,
                            timing:request.timing,warning:request.warning,stamps:ids)
                        error=nil
                    }
                }
            } catch is CancellationError {return}
            catch let fault {
                // RollingMemory deliberately gives DMA priority over a read.
                // Leave the last complete snapshot in place until a fresh
                // intersection can be copied from every card.
                if !rolling || !running {error=fault.scopeDescription}
            }
            do {try await Task.sleep(nanoseconds:running ? 42_000_000:140_000_000)} catch {return}
        }
    }

    private func render(_ context:inout GraphicsContext,_ size:CGSize) {
        let overlay=scope.layout.overlay,visible=shown,n=overlay ? 1:max(1,visible.count)
        let w=size.width-Self.left-Self.right,h=size.height-top-bottom
        guard w>10,h>10 else {return}
        let height=h/Double(n)
        func x(_ ns:Double)->Double {Self.left+w*window.position(ns)}
        func label(_ s:String,_ point:CGPoint,_ color:Color,_ anchor:UnitPoint = .leading,
                   bold:Bool=false) {
            let text=Text(verbatim:s).font(mono(11,bold ? .semibold:.regular)).foregroundColor(color)
            context.draw(text,at:point,anchor:anchor)
        }
        let zero=x(0),end=top+h
        var grid=Path(),bold=Path()
        for i in 0...10 {
            let a=Self.left+w*Double(i)/10
            grid.move(to:.init(x:a,y:top));grid.addLine(to:.init(x:a,y:end))
            if i%(window.timeDigits>6 || w<575 ? 5:2)==0 {
                let s=window.label(window.time(Double(i)/10))
                label(s,.init(x:a,y:end+14),DeskColor.muted,i==0 ? .leading:i==10 ? .trailing:.center)
            }
        }
        for row in 0...n {
            let y=top+height*Double(row)
            bold.move(to:.init(x:Self.left,y:y));bold.addLine(to:.init(x:Self.left+w,y:y))
            if row<n {
                let divs=overlay ? 8:4
                for i in 1..<divs {
                    let yy=y+height*Double(i)/Double(divs)
                    grid.move(to:.init(x:Self.left,y:yy));grid.addLine(to:.init(x:Self.left+w,y:yy))
                }
            }
        }
        context.stroke(grid,with:.color(DeskColor.line),lineWidth:0.7)
        context.stroke(bold,with:.color(DeskColor.muted.opacity(0.32)),lineWidth:0.8)
        let empty=visible.allSatisfy {snapshot.lines[$0]==nil}
        // Distribute the overlay legend over the available height. In a
        // crowded chassis, collapse the scale line before skipping names.
        let labelHeight=overlay ? min(41,h/Double(max(1,visible.count))):height
        let labelStride=max(1,Int(ceil(14/labelHeight)))
        let scaleFits=labelHeight>=34
        for (i,key) in visible.enumerated() {
            let y=top+height*Double(overlay ? 0:i)
            let mid=y+height/2-height*(scope.layout.offset[key] ?? 0)
            let full=Double(snapshot.lines[key]?.millivolts==false ? 1024:1000)/gain(key)
            let per=full/Double(overlay ? 8:4)
            let color=key.color
            let at=top+(Double(i)+0.5)*labelHeight
            if i%labelStride==0 {
                label(key.name,.init(x:12,y:at-(scaleFits ? 8:0)),color,bold:true)
                if scaleFits {label(value(per,key:key)+"/div",.init(x:12,y:at+9),DeskColor.muted)}
            }
            guard let line=snapshot.lines[key] else {
                if !empty && !overlay && height>25 {
                    label(rolling ? L("Waiting for data"):running ? L("Waiting for a hardware edge"):L("No trigger records yet"),
                          .init(x:Self.left+w/2,y:y+height/2),DeskColor.muted,.center)
                }
                continue
            }
            var part=context
            part.clip(to:Path(CGRect(x:Self.left,y:y,width:w,height:height)))
            var path=Path()
            let single=line.points,clock=line.clock
            var width=1.0,connections=Path()
            var last:(Int,Double,Double)?
            var first=true
            for band in line.bands {
                let a=x(clock.time(band.first)),py=mid-height*band.high/full
                if single {
                    if first {path.move(to:.init(x:a,y:py));first=false}
                    else {path.addLine(to:.init(x:a,y:py))}
                } else {
                    let b=x(clock.time(band.last+1))
                    width=max(width,b-a+0.1)
                    let bottom=mid-height*band.low/full
                    path.move(to:.init(x:(a+b)/2,y:py))
                    path.addLine(to:.init(x:(a+b)/2,y:max(py+1.1,bottom)))
                    if let prior=last,prior.0+1==band.first {
                        if prior.2<py {
                            connections.move(to:.init(x:a,y:prior.2));connections.addLine(to:.init(x:a,y:py))
                        } else if prior.1>bottom {
                            connections.move(to:.init(x:a,y:prior.1));connections.addLine(to:.init(x:a,y:bottom))
                        }
                    }
                    last=(band.last,py,bottom)
                }
            }
            part.stroke(path,with:.color(color.opacity(0.94)),lineWidth:single ? 1.3:width)
            if !single {part.stroke(connections,with:.color(color.opacity(0.9)),lineWidth:1)}
            var marker=Path()
            marker.move(to:.init(x:Self.left-6,y:mid-4))
            marker.addLine(to:.init(x:Self.left,y:mid))
            marker.addLine(to:.init(x:Self.left-6,y:mid+4));marker.closeSubpath()
            context.fill(marker,with:.color(color))
        }
        if !rolling,(Self.left...Self.left+w).contains(zero) {
            var line=Path()
            line.move(to:.init(x:zero,y:top));line.addLine(to:.init(x:zero,y:end))
            context.stroke(line,with:.color(DeskColor.amber.opacity(0.8)),style:.init(lineWidth:1,dash:[4,4]))
            var flag=Path()
            flag.move(to:.init(x:zero-5,y:top-7));flag.addLine(to:.init(x:zero+5,y:top-7))
            flag.addLine(to:.init(x:zero,y:top));flag.closeSubpath()
            context.fill(flag,with:.color(DeskColor.amber))
        }
        if empty {
            let title=rolling ? (running ? L("Waiting for data"):L("Start to fill the rolling window")) :
                (running ? L("Waiting for a hardware edge"):L("No trigger records yet"))
            let pos=CGPoint(x:Self.left+w/2,y:top+h/2)
            let box=CGRect(x:pos.x-122,y:pos.y-18,width:244,height:36)
            context.fill(Path(roundedRect:box,cornerRadius:8),with:.color(DeskColor.panel))
            label(title,pos,DeskColor.ink,.center,bold:true)
        }
        if let cursor=marker {
            var line=Path()
            let pos=Self.left+w*cursor
            line.move(to:.init(x:pos,y:top));line.addLine(to:.init(x:pos,y:end))
            context.stroke(line,with:.color(DeskColor.ink.opacity(0.8)),lineWidth:1)
        }
    }
}
#endif
