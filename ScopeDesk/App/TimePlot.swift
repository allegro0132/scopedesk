import SwiftUI
#if os(macOS)
import AppKit
import QuartzCore
#endif

struct PlotGeometry {
    let width: CGFloat
    let height: CGFloat
    let left: CGFloat = 56
    let top: CGFloat = 16

    init(_ size: CGSize) {
        width = max(1, size.width - 76)
        height = max(1, size.height - 44)
    }
    var rect: CGRect { CGRect(x: left, y: top, width: width, height: height) }
    func x(_ fraction: Double) -> CGFloat { left + width * fraction }
    func y(_ fraction: Double) -> CGFloat { top + height * fraction }
    func fraction(_ point: CGPoint) -> Double { min(1, max(0, (point.x - left) / width)) }

    // The captured edge and the next trigger handle can share the same pixel.
    func referenceBadge(at edge:CGFloat, trigger:CGFloat?, occupied:(CGFloat)->Bool) -> CGRect {
        let direction:CGFloat = edge > rect.midX ? -1 : 1
        let half:CGFloat = 36
        let handle = trigger.map { $0 < left ? left+16 : $0 > rect.maxX ? rect.maxX-16 : $0 }
        for side in [direction, -direction] {
            let center = edge + side * (half+22)
            guard center-half >= left, center+half <= rect.maxX else {continue}
            if let handle, abs(center-handle) < half+21 {continue}
            if !occupied(center) {
                return CGRect(x:center-half,y:0,width:2*half,height:15)
            }
        }
        let center = min(rect.maxX-half,max(left+half,edge+direction*(half+10)))
        return CGRect(x:center-half,y:top+6,width:2*half,height:15)
    }

    func grid(_ context: inout GraphicsContext, rows: Int = 8, columns: Int = 10) {
        var major = Path(), minor = Path()
        for k in 0...columns {
            let u = Double(k) / Double(columns)
            major.move(to: CGPoint(x: x(u), y: top))
            major.addLine(to: CGPoint(x: x(u), y: y(1)))
            if k < columns {
                for j in 1..<5 {
                    let p = x(u + Double(j) / Double(5 * columns))
                    minor.move(to: CGPoint(x: p, y: y(1)))
                    minor.addLine(to: CGPoint(x: p, y: y(1) - 4))
                }
            }
        }
        for k in 0...rows {
            let v = Double(k) / Double(rows)
            major.move(to: CGPoint(x: left, y: y(v)))
            major.addLine(to: CGPoint(x: x(1), y: y(v)))
        }
        context.stroke(major, with: .color(.white.opacity(0.10)), lineWidth: 0.75)
        context.stroke(minor, with: .color(.white.opacity(0.32)), lineWidth: 1)
    }

    func label(_ value: String, _ x: CGFloat, _ y: CGFloat, _ context: inout GraphicsContext,
               anchor: UnitPoint = .center, color: Color = DeskColor.muted,
               size: CGFloat = 10, weight: Font.Weight = .regular) {
        let text = Text(value).font(mono(size, weight)).foregroundColor(color)
        context.draw(text, at: CGPoint(x: x, y: y), anchor: anchor)
    }

    func rule(_ u: CGFloat, color: Color, _ context: inout GraphicsContext, dashed: Bool = false) {
        var path = Path()
        path.move(to: CGPoint(x: u, y: top))
        path.addLine(to: CGPoint(x: u, y: y(1)))
        context.stroke(path, with: .color(color), style: StrokeStyle(lineWidth: 1, dash: dashed ? [4, 4] : []))
    }
}

struct Lane {
    let name: String
    let index: PeakIndex
    let color: Color
    let center: Double
    var division: Double
    var position: Double
    var height: Double
    let divisions: Int
    let shift: Double
    #if PXIE_NATIVE_DESK && os(macOS)
    var physical:ScopeInput?
    #endif
    var remote=false

    func y(_ value: Double) -> Double {
        let scale = max(division * Double(divisions), 1e-280)
        let displacement = min(10_000, max(-10_000, (center - value) / scale))
        return position + height * (displacement - shift * 0.5)
    }

    func level(at y:Double) -> Double {
        center - ((y-position)/height + shift*0.5) * division * Double(divisions)
    }

    // Use identical geometry for drawing and hit testing. Merge overlapping
    // labels into groups centered on their traces, keeping the plot untouched.
    static func overlayLabels(_ lanes:[Lane],in grid:PlotGeometry) -> [String:CGRect] {
        guard !lanes.isEmpty else {return [:]}
        let step=min(38,grid.height/CGFloat(lanes.count))
        let sorted=lanes.sorted {$0.y($0.center)<$1.y($1.center)}
        var groups=[(start:CGFloat,count:Int)]()
        for lane in sorted {
            var start=grid.y(lane.y(lane.center)),count=1
            while let last=groups.last,last.start+CGFloat(last.count)*step>start {
                groups.removeLast()
                start=last.start+(start-last.start-CGFloat(last.count)*step)*CGFloat(count)/CGFloat(count+last.count)
                count+=last.count
            }
            groups.append((start,count))
        }
        var boxes=[String:CGRect](),index=0
        for group in groups {
            let low=grid.top+(CGFloat(index)+0.5)*step
            let high=grid.y(1)-(CGFloat(sorted.count-index)-0.5)*step
            let first=min(high,max(low,group.start))
            for i in 0..<group.count {
                boxes[sorted[index].name]=CGRect(x:0,y:first+(CGFloat(i)-0.5)*step,width:grid.left,height:step)
                index+=1
            }
        }
        return boxes
    }

    static func automaticDivision(span:Double,divisions:Int,fallback:Double=2) -> Double {
        let desired=(span>0 ? span:fallback)*1.20/Double(divisions)
        let base=pow(10.0,floor(log10(max(1e-280,desired))))
        let step=[1.0,1.25,1.5,2,2.5,3,4,5,6,8,10].first {$0*base>=desired} ?? 10
        return base*step
    }

    @MainActor static func make(_ desk: DeskModel) -> [Lane] {
        let names = desk.visible
        let rows = desk.stacked ? max(1, names.count) : 1
        let divisions = rows == 1 ? 8 : rows == 2 ? 4 : 2
        let reference = desk.activeReference
        var levels = names.compactMap { name -> ClosedRange<Double>? in
            if let live=desk.liveLevels[name] {return live}
            guard let m=desk.page.metrics[name] else {return nil}
            return m.minimum...m.maximum
        }
        if let reference {levels.append(reference.metrics.minimum...reference.metrics.maximum)}
        let overlayPeak = levels.map {max(abs($0.lowerBound),abs($0.upperBound))}.max() ?? 1
        // Preserve the difference between channels. A common DC offset
        // need not consume most of the height of a corrected overlay.
        let lower=levels.map(\.lowerBound).min() ?? 0
        let upper=levels.map(\.upperBound).max() ?? 0
        let centered=desk.frame.metadata.details["firDisplay"] != nil && upper>lower
        let sharedCenter=centered ? (upper+lower)*0.5:0
        let sharedSpan=centered ? upper-lower:2*overlayPeak
        return names.enumerated().compactMap { k, name in
            guard let index=desk.page.index(name),let m=desk.page.metrics[name] else {return nil}
            let fixed = name == desk.primary ? reference?.metrics : nil
            // Hardware history can move from a flat plateau to an edge.
            // Fit the loaded window, including every bin's low/high, instead
            // of the retained overview used to stabilize rolling Live.
            let bounds:ClosedRange<Double>
            if desk.stacked,desk.liveReferenceGuide != nil {
                let range=desk.viewport.range.clamped(to:index.samples.indices)
                if range.isEmpty || range==index.samples.indices {
                    bounds=m.minimum...m.maximum
                } else if let summary=desk.page.moments[name] {
                    let part=summary.measure(range,timing:m,dt:desk.frame.intervalS ?? 1)
                    bounds=part.minimum...part.maximum
                } else {
                    let pair=index.extrema(range)
                    bounds=index.samples[pair.low]...index.samples[pair.high]
                }
            } else {
                bounds=desk.liveLevels[name] ?? (m.minimum...m.maximum)
            }
            let low = min(bounds.lowerBound, fixed?.minimum ?? bounds.lowerBound)
            let high = max(bounds.upperBound, fixed?.maximum ?? bounds.upperBound)
            let center = desk.stacked ? (high + low) * 0.5 : sharedCenter
            let span = desk.stacked ? high - low : sharedSpan
            let fallback = desk.frame.unit == "V" ? 0.02 : 2.0
            let division=automaticDivision(span:span,divisions:divisions,fallback:fallback)
            let style = desk.vertical[name] ?? .init()
            return Lane(name: name, index: index, color: DeskColor.trace(name), center: desk.stacked ? style.center ?? center : center,
                        division: (style.baseDivision ?? division) / style.gain,
                        position: (Double(desk.stacked ? k : 0) + 0.5) / Double(rows),
                        height: 1 / Double(rows), divisions: divisions, shift: desk.stacked ? 0:style.shift)
        }
    }

    func path(_ range: Range<Int>, _ rect: CGRect, using reference: PeakIndex? = nil,
              visible: CGRect? = nil) -> Path {
        let index = reference ?? self.index
        var p = Path()
        let n = CGFloat(max(1, range.count - 1))
        let pixels = max(1, Int(min(rect.width,visible?.width ?? rect.width)))
        var shown=range
        if let visible,rect.width>visible.width,range.count>1 {
            guard rect.intersects(visible) else {return p}
            let left=Int(floor((visible.minX-rect.minX)*n/rect.width))
            let right=Int(ceil((visible.maxX-rect.minX)*n/rect.width))
            shown=(range.lowerBound+max(0,left))..<min(range.upperBound,range.lowerBound+right+1)
        }
        func point(_ i: Int) -> CGPoint {
            CGPoint(x: rect.minX + CGFloat(i - range.lowerBound) * rect.width / n,
                    y: rect.minY + rect.height * y(index.samples[i]))
        }
        p.move(to: point(shown.lowerBound))
        if range.count == 1 {
            p.addLine(to: CGPoint(x: rect.maxX, y: point(range.lowerBound).y))
        } else if shown.count <= pixels * 2 {
            for i in shown.dropFirst() { p.addLine(to: point(i)) }
        } else {
            for pair in index.envelope(shown, bins: pixels) {
                p.addLine(to: point(pair.first))
                if pair.first != pair.last { p.addLine(to: point(pair.last)) }
            }
            p.addLine(to: point(shown.upperBound - 1))
        }
        return p
    }

    /// Anchor windows to the record, even when a pan starts mid-bucket.
    /// At low zoom combine *whole* buckets to bound the drawing cost.
    func peaks(_ range: Range<Int>, width: Int, rect: CGRect) -> (Path, Path) {
        let bins = max(1, Int(rect.width))
        let stride = width * max(1, (range.count + width * bins - 1) / (width * bins))
        let scale = rect.width / Double(max(1, range.count - 1))
        var band = Path(), limits = Path()
        var start = range.lowerBound / stride * stride
        while start < range.upperBound {
            let end = min(start + stride, index.samples.count)
            let pair = index.extrema(start..<end)
            let top = rect.minY + rect.height * y(index.samples[pair.high])
            let bottom = rect.minY + rect.height * y(index.samples[pair.low])
            let left = max(rect.minX, rect.minX + (Double(start - range.lowerBound) - 0.5) * scale)
            let right = min(rect.maxX, rect.minX + (Double(end - range.lowerBound) - 0.5) * scale)
            band.addRect(CGRect(x: left, y: top, width: max(1, right - left), height: max(1, bottom - top)))
            if right - left >= 3 {
                for level in [top, bottom] {
                    limits.move(to: CGPoint(x: left + 0.5, y: level))
                    limits.addLine(to: CGPoint(x: right - 0.5, y: level))
                }
            }
            start = end
        }
        return (band, limits)
    }
}

extension DeskModel {
    /// A hardware trigger belongs to the record, like the software trigger.
    /// Zoom and pan move its marker with the samples. A new setting moves
    /// the marker by that part of a record, to the next captured edge.
    func hardwareTriggerSample(_ position:Double)->Double {
        guard let guide=liveReferenceGuide else {
            return Double(viewport.bounds.lowerBound)+position*Double(viewport.bounds.count-1)
        }
        guard let p=guide.pretrigger else {return guide.edge}
        // An automatic analysis window follows the trigger at the same
        // fraction as the record. Use its length in displayed sample units.
        let span=deepOrigin.map {Double($0.points)/Double(max(1,(historyTrace?.span ?? frame.count)/max(1,frame.count)))}
            ?? Double(frame.count)
        return guide.edge+(position-p.fraction)*min(p.length,span)
    }
    /// Place on the time plot, including a zoom or pan that is still loading.
    func hardwareTriggerFraction(_ position:Double)->Double {
        (hardwareTriggerSample(position)-Double(viewport.range.lowerBound))
            / Double(max(1,viewport.range.count-1))*pendingTimeScale+displayOffset
    }
    func hardwareTriggerPosition(at fraction:Double)->Double {
        let first=hardwareTriggerFraction(0),travel=hardwareTriggerFraction(1)-first
        return travel>0 ? (fraction-first)/travel:0.5
    }
    func amplitude(_ value:Double, _ name:String, width:Bool=false, digits:Int=4) -> String {
        adcScale(name)?.text(value,.preferred,width:width,digits:digits) ?? compact(value,page.unit(name),digits:digits)
    }
    func divisionLabel(_ lane: Lane) -> String {
        amplitude(lane.division,lane.name,width:true) + "/div"
    }

    func channelTitle(_ name:String) -> String {
        inputLabel(name)
    }

    func xValue(_ index: Int) -> String {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let saved=liveGrid,saved.page==page.id,!armed {
            return saved.axis.display.label(saved.axis.time(index))
        }
        #endif
        if let window=historyTrace,frame.metadata.format=="live",let interval=frame.intervalS {
            let width=Double(window.span)/Double(frame.count)
            if armed {
                let target=(pannedTriggerLocal ?? alignedTriggerSample).map {Double($0)} ?? (window.plotPosition*Double(window.span-1)).rounded()
                return compact((Double(index)-target/width)*interval,"s",digits:7)
            }
            return compact((Double(index-frame.count+1)-(Double(window.behind)+width-1)/width)*interval,"s",digits:7)
        }
        if armed,frame.metadata.format=="live",frame.metadata.details["preview"]=="true",
           let interval=frame.intervalS {
            // A missed frame has no measured event, but its display origin
            // must not jump to the absolute acquisition clock.
            let anchor=Int((trigger.position*Double(frame.count-1)).rounded())
            return compact(Double(index-anchor)*interval,"s",digits:5)
        }
        if let interval = frame.intervalS, let event = match {
            return compact(Double(index - event.index) * interval, "s", digits: 5)
        }
        if let i=bufferReferenceIndex,!sdTDCOrigin,let dt=frame.intervalS {
            return compact(Double(index-i)*dt,"s",digits:5)
        }
        if deepOrigin != nil,let dt=frame.intervalS,let t=frame.time(index) {
            // Tell neighbouring samples apart, even 100 ms from the trigger.
            let digits=Int(ceil(log10(max(1,abs(t)/dt))))+1
            return compact(t,"s",digits:min(13,max(5,digits)))
        }
        if let t = frame.time(index) {
            // A short window may be seconds from the start of acquisition.
            let digits = frame.metadata.details["preview"]=="true" || frame.metadata.format=="live" ? 13:5
            return compact(t, "s", digits: digits)
        }
        return "#" + String(frame.first + index)
    }

    func duration(_ steps: Int, per divisions: Int = 1) -> String {
        let points = Double(steps) / Double(divisions)
        if let dt = frame.intervalS { return compact(points * dt, "s") }
        return compact(points) + L(" samples")
    }
}

// Interpolate only the lane centers. Live keeps supplying fresh samples,
// and a second swap starts at the current on-screen positions.
struct LaneMotion {
    static let duration=0.18
    let start:Double
    let origins:[String:Double]

    func position(_ name:String,to destination:Double,at time:Double) -> Double {
        guard let origin=origins[name] else {return destination}
        let t=min(1,max(0,(time-start)/Self.duration))
        let remaining=(1-t)*(1-t)*(1+2*t)
        return destination+(origin-destination)*remaining
    }
}

/// Hardware settings describe the next record. The marker rests on the captured
/// edge until another position is requested.
struct HardwareTriggerAxes {
    let channel: String?
    let steps: Int
    let limits: ClosedRange<Int>
    /// Trigger position in 1/1000 of the record.
    let position: Int
    /// Where the card puts the trigger for such a position. It counts whole
    /// ticks, and an onboard record has a few points on both sides.
    let place: (Int) -> Double
    let setSteps: ((Int) -> Void)?
    let setPosition: ((Int) -> Void)?
    var editing:((Bool)->Void)?=nil
    var levelText:((Double)->String)?=nil

    func step(at mv: Double) -> Int {
        guard mv.isFinite else { return steps }
        return Int(min(Double(limits.upperBound), max(Double(limits.lowerBound), mv / 2.5)).rounded())
    }
    func position(at fraction: Double) -> Int {
        guard fraction.isFinite else { return position }
        return Int((min(1, max(0, fraction)) * 1000).rounded())
    }
}

// Freeze the coordinate transform at mouse-down. A newly published record
// must not move the grab point or change the distance per hardware step.
struct TriggerHandleMotion {
    let origin:CGFloat
    let value:Double
    let unitsPerPoint:Double
    let bounds:ClosedRange<Double>

    func sample(_ delta:CGFloat)->(pixel:CGFloat,setting:Double) {
        guard delta.isFinite,unitsPerPoint.isFinite,unitsPerPoint != 0 else {return (origin,value)}
        let next=min(bounds.upperBound,max(bounds.lowerBound,value+delta*unitsPerPoint))
        return (origin+(next-value)/unitsPerPoint,next)
    }
}

#if os(macOS)
// Pointer events move three composited layers. No observable state or new
// waveform display list is needed for an intermediate mouse location.
@MainActor private final class TriggerPointer {
    weak var feedback:TriggerLayerView?
    var delta:CGFloat=0 {didSet {feedback?.move(delta)}}
}

private struct TriggerFeedback:NSViewRepresentable {
    let pointer:TriggerPointer
    let motion:TriggerHandleMotion
    let grid:PlotGeometry
    let axes:HardwareTriggerAxes
    let verticalRange:ClosedRange<CGFloat>?

    func makeNSView(context:Context)->TriggerLayerView {TriggerLayerView(frame:.zero)}
    func updateNSView(_ view:TriggerLayerView,context:Context) {
        pointer.feedback=view
        view.configure(self)
    }
    static func dismantleNSView(_ view:TriggerLayerView,coordinator:()) {view.detach()}
}

private final class TriggerLayerView:NSView {
    override var isFlipped:Bool {true}
    override func hitTest(_ point:NSPoint)->NSView? {nil}
    private let line=CAShapeLayer(),handle=CATextLayer(),value=CATextLayer()
    private var input:TriggerFeedback?
    private let amber=NSColor(DeskColor.amber).cgColor
    override init(frame:NSRect) {
        super.init(frame:frame)
        wantsLayer=true
        line.strokeColor=amber
        line.lineDashPattern=[5,4]
        line.lineWidth=1
        for text in [handle,value] {
            text.alignmentMode = .center
            text.cornerRadius=4
            text.font=NSFont.monospacedSystemFont(ofSize:12,weight:.semibold)
            text.fontSize=12
        }
        handle.foregroundColor=NSColor(DeskColor.background).cgColor
        handle.backgroundColor=amber
        value.foregroundColor=amber
        value.backgroundColor=NSColor(DeskColor.background).withAlphaComponent(0.94).cgColor
        value.bounds=CGRect(x:0,y:0,width:96,height:18)
        for item in [line,handle,value] {layer?.addSublayer(item)}
    }
    required init?(coder:NSCoder) {nil}
    func detach() {
        if input?.pointer.feedback === self {input?.pointer.feedback=nil}
        input=nil
    }
    func configure(_ next:TriggerFeedback) {
        input=next
        let g=next.grid,vertical=next.verticalRange != nil
        let path=CGMutablePath()
        path.move(to:.zero)
        path.addLine(to:vertical ? CGPoint(x:g.width,y:0):CGPoint(x:0,y:g.height))
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for item in [line,handle,value] {item.contentsScale=window?.backingScaleFactor ?? 2}
        line.path=path
        handle.string=vertical ? "↕":"↔T"
        handle.bounds=CGRect(x:0,y:0,width:vertical ? 23:30,height:16)
        move(next.pointer.delta)
        CATransaction.commit()
    }
    func move(_ delta:CGFloat) {
        guard let input else {return}
        let g=input.grid,sample=input.motion.sample(delta)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        let label:String
        if let range=input.verticalRange {
            let y=min(range.upperBound,max(range.lowerBound,sample.pixel))
            line.position=CGPoint(x:g.left,y:y)
            handle.position=CGPoint(x:g.x(1)+7.5,y:y)
            value.position=CGPoint(x:g.x(1)-60,y:y<g.top+24 ? y+15:y-15)
            let mv=Double(input.axes.step(at:sample.setting))*2.5
            label=input.axes.levelText?(mv) ?? compact(mv,"mV")
        } else {
            let x=max(g.left,min(g.x(1),sample.pixel))
            line.position=CGPoint(x:x,y:g.top)
            handle.position=CGPoint(x:x,y:8)
            value.position=CGPoint(x:max(g.left+48,min(g.x(1)-48,x)),y:g.top+13)
            label=String(format:"%.1f%%",Double(input.axes.position(at:sample.setting))/10)
        }
        if value.string as? String != label {value.string=label}
        CATransaction.commit()
    }
}
#else
// Only this small overlay subscribes to pointer motion. TimePlot itself
// updates on grab/release and on normal acquisition publications.
private final class TriggerPointer:ObservableObject {
    @Published var delta:CGFloat=0
}

private struct TriggerFeedback:View {
    @ObservedObject var pointer:TriggerPointer
    let motion:TriggerHandleMotion
    let grid:PlotGeometry
    let axes:HardwareTriggerAxes
    let verticalRange:ClosedRange<CGFloat>?
    var body:some View {
        let sample=motion.sample(pointer.delta)
        Canvas {context,_ in
            let g=grid
            if let verticalRange {
                let y=min(verticalRange.upperBound,max(verticalRange.lowerBound,sample.pixel))
                var line=Path()
                line.move(to:CGPoint(x:g.left,y:y))
                line.addLine(to:CGPoint(x:g.x(1),y:y))
                context.stroke(line,with:.color(DeskColor.amber.opacity(0.7)),style:StrokeStyle(lineWidth:1,dash:[5,4]))
                let box=CGRect(x:g.x(1)-4,y:y-8,width:23,height:16)
                context.fill(Path(roundedRect:box,cornerRadius:4),with:.color(DeskColor.amber))
                g.label("↕",box.midX,y,&context,color:DeskColor.background,size:13,weight:.bold)
                g.label(compact(Double(axes.step(at:sample.setting))*2.5,"mV"),g.x(1)-10,y-11,&context,
                        anchor:.trailing,color:DeskColor.amber,size:12,weight:.bold)
            } else {
                let x=min(g.x(1),max(g.left,sample.pixel))
                g.rule(x,color:DeskColor.amber,&context,dashed:true)
                context.fill(Path(roundedRect:CGRect(x:x-15,y:0,width:30,height:16),cornerRadius:4),with:.color(DeskColor.amber))
                g.label("↔T",x,8,&context,color:DeskColor.background,size:11,weight:.bold)
                let percent=axes.place(axes.position(at:sample.setting))*100
                g.label(String(format:"%.1f%%",percent),min(g.x(1)-24,max(g.left+24,x)),g.top+12,&context,
                        color:DeskColor.amber,size:12,weight:.bold)
            }
        }.allowsHitTesting(false)
    }
}

#endif

// Hover changes only the text. The scroll extent and every channel origin
// are determined by the plot width and the number of displayed inputs.
struct TimeReadoutColumns {
    let stacked:Bool
    let channel:CGFloat
    init(width:CGFloat,count:Int) {
        let n=CGFloat(max(1,count))
        let remaining=width-32-105-15*(n+1)
        stacked=remaining<100+146*n
        channel=min(202,max(134,((remaining-(stacked ? 0:115))/n).rounded(.down)))
    }
}

struct TimePlot: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var motion:LaneMotion?
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts
    @ObservedObject var desk: DeskModel
    var hardware: HardwareTriggerAxes? = nil
    #if PXIE_NATIVE_DESK && os(macOS)
    var group:ScopePresentation?
    #endif
    private func pick(_ lane:Lane) {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let group,let key=lane.physical {group.link.select(key,desk);return}
        #endif
        desk.selectInput(lane.name)
    }
    private func title(_ lane:Lane)->String {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let key=lane.physical {return key.short}
        #endif
        return desk.channelTitle(lane.name)
    }
    private func reading(_ lane:Lane,_ i:Int?)->String {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let group,let key=lane.physical,let s=group.scale(key,desk) {
            guard let i else {return s.text(lane.division,preference,width:true)+"/div"}
            if lane.remote {
                guard let grid=group.peers.grid,let sample=group.peers.lines[key]?.read(grid.time(i)) else {return "—"}
                let lo=s.text(sample.low,preference)
                return sample.low==sample.high ? lo:lo+"…"+s.text(sample.high,preference)
            }
            return s.text(lane.index.samples[i],preference)
        }
        #endif
        guard !lane.remote else {return "—"}
        return i.map {desk.amplitude(lane.index.samples[$0],lane.name)} ?? desk.divisionLabel(lane)
    }
    @State private var hover: Double?
    @State private var dragStart: ScopeViewport?
    @State private var cursorA: Bool?
    #if os(iOS)
    @State private var pinch:TimeZoomMotion?
    @State private var pinchEnded=false
    @State private var pinchView:ScopeViewport?
    @GestureState private var pinching=false
    private let dragThreshold:CGFloat=4

    // Resolve single and double taps together. A first tap must not switch
    // the trigger input or move a cursor when the user is zooming.
    private func taps(in grid:PlotGeometry,lanes:[Lane],view:ScopeViewport) -> some Gesture {
        SpatialTapGesture(count:2).exclusively(before:SpatialTapGesture()).onEnded { result in
            guard !pinching else {return}
            switch result {
            case .first(let tap):
                if grid.rect.contains(tap.location) {
                    pinch=nil
                    desk.zoomTime(2,anchor:grid.fraction(tap.location))
                }
            case .second(let tap):
                let point=tap.location
                switch dragTarget(point,grid,lanes,view) {
                case .channel(let lane): pick(lane)
                case .waveform where grid.rect.contains(point):
                    if desk.cursors {
                        let sample=view.index(at:(grid.fraction(point)-desk.displayOffset)/desk.pendingTimeScale)
                        if abs(sample-desk.a)<=abs(sample-desk.b) {desk.a=sample} else {desk.b=sample}
                    } else if desk.stacked,let lane=lanes.first(where:{
                        abs(grid.y($0.position)-point.y) <= grid.height*$0.height/2
                    }) {pick(lane)}
                default:break
                }
            }
        }
    }
    #else
    private let dragThreshold:CGFloat=0
    #endif

    #if os(iOS)
    private func magnify(_ scale:Double,ended:Bool,anchor:Double?=nil) {
        guard scale.isFinite,scale>0 else {return}
        var zoom=pinchEnded ? nil:pinch
        if zoom==nil {
            zoom=desk.timeZoomMotion(anchor:anchor ?? hover ?? 0.5)
            pinchView=desk.horizontalView
        }
        zoom?.target(scale,at:ProcessInfo.processInfo.systemUptime)
        pinchEnded=ended
        if reduceMotion,let zoom {
            desk.moveHorizontal(zoom.view(scale),panning:false)
            pinchView=desk.horizontalView
            pinch=ended ? nil:zoom
        } else {pinch=zoom}
    }

    @MainActor private func animatePinch() async {
        while !Task.isCancelled,let zoom=pinch,!reduceMotion {
            guard desk.plot == .time,desk.horizontalView==pinchView else {pinch=nil;return}
            let now=ProcessInfo.processInfo.systemUptime
            let next=zoom.presentation(at:now)
            if next != pinchView {
                pinchView=next
                desk.moveHorizontal(next,panning:false)
            }
            if pinchEnded && zoom.settled(at:now) {pinch=nil;return}
            do {try await Task.sleep(nanoseconds:16_000_000)} catch {return}
        }
    }
    #endif
    private enum AxisDrag {
        case hardwareLevel(String, TriggerHandleMotion, ClosedRange<CGFloat>), hardwarePosition(TriggerHandleMotion)
        case level(Lane), position(ScopeViewport), channel(Lane), waveform
    }
    @State private var axisDrag:AxisDrag?
    @State private var pointer=TriggerPointer()
    @GestureState private var touchingPlot=false
    private func endAxisEdit() {
        guard movingLevel || movingPosition else {return}
        axisDrag=nil
        hardware?.editing?(false)
    }
    private var movingLevel:Bool {if case .hardwareLevel=axisDrag {return true};return false}
    private var movingPosition:Bool {if case .hardwarePosition=axisDrag {return true};return false}
    private var axisChannel: String? {
        if let hardware { return hardware.channel }
        return desk.triggerChannel
    }
    private var axisLevel: Double {
        if let hardware { return Double(hardware.steps) * 2.5 }
        return desk.trigger.level
    }
    private var axisPosition: Double {
        if let hardware {
            return hardware.place(hardware.position)
        }
        return desk.bufferTriggerPosition
    }
    private var showAxes:Bool {
        if hardware != nil { return true }
        return desk.liveReferenceGuide==nil && (desk.inspector == 1 || desk.armed) && desk.capture.mode != .roll
    }

    private func move(_ lane:Lane,by dy:CGFloat,in grid:PlotGeometry) {
        #if PXIE_NATIVE_DESK && os(macOS)
        if let group,let key=lane.physical {
            if desk.stacked {
                let i=Int(floor((lane.position+dy/grid.height)/lane.height))
                group.link.move(key,to:min(group.link.shown.count-1,max(0,i)))
            } else {
                group.link.scope.layout.offset[key]=max(-0.48,min(0.48,lane.shift*0.5-dy/grid.height))
            }
            return
        }
        #endif
        if desk.stacked {
            let names=desk.visible
            guard let current=names.firstIndex(of:lane.name) else {return}
            let row=(lane.position+dy/grid.height)/lane.height
            // Leave a small dead band around a boundary when reversing.
            let margin=min(0.08,6/(grid.height*lane.height))
            guard row<Double(current)-margin || row>Double(current+1)+margin else {return}
            let target=min(names.count-1,max(0,Int(floor(row))))
            guard target != current else {return}
            if !reduceMotion {
                let now=ProcessInfo.processInfo.systemUptime
                var origins=[String:Double]()
                for (i,name) in names.enumerated() {
                    let center=(Double(i)+0.5)/Double(names.count)
                    origins[name]=motion?.position(name,to:center,at:now) ?? center
                }
                motion=LaneMotion(start:now,origins:origins)
            }
            desk.moveLane(lane.name,to:target)
            return
        }
        if desk.primary != lane.name {desk.select(lane.name)}
        var style=desk.vertical[lane.name] ?? .init()
        style.shift=min(1,max(-1,lane.shift-2*dy/(grid.height*lane.height)))
        desk.vertical[lane.name]=style
    }

    private func positionX(_ view:ScopeViewport, _ grid:PlotGeometry) -> CGFloat {
        if hardware != nil { return grid.x(desk.hardwareTriggerFraction(axisPosition)) }
        if desk.frame.metadata.format=="live" {return grid.x(desk.plotTriggerPosition)}
        let sample=Double(view.bounds.lowerBound)+desk.trigger.position*Double(view.bounds.count-1)
        return grid.x(min(1,max(0,(sample-Double(view.range.lowerBound))/Double(max(1,view.range.count-1)))))
    }

    private func dragTarget(_ p:CGPoint,_ grid:PlotGeometry,_ lanes:[Lane],_ view:ScopeViewport) -> AxisDrag {
        if let hardware, hardware.setPosition != nil, p.y <= grid.top+5 {
            // Outside the plot the marker is a label at the nearer edge.
            let u=positionX(view,grid)
            let handle=u<grid.left ? grid.left+16:u>grid.x(1) ? grid.x(1)-16:u
            if abs(p.x-handle) <= 21 {
                let travel=(desk.hardwareTriggerFraction(1)-desk.hardwareTriggerFraction(0))*grid.width
                let start=hardware.place(hardware.position)
                return .hardwarePosition(TriggerHandleMotion(origin:u,value:start,
                    unitsPerPoint:travel>0 ? 1/travel:0,bounds:0...1))
            }
        }
        if hardware == nil,showAxes,desk.frame.metadata.format=="live",p.y<=grid.top,
           abs(p.x-positionX(view,grid))<=15 {return .position(desk.horizontalView)}
        if p.x < grid.left {
            let boxes=desk.stacked ? [:] : Lane.overlayLabels(lanes,in:grid)
            if let lane=lanes.first(where:{desk.stacked ? abs(grid.y($0.position)-p.y) <= grid.height*$0.height/2 : boxes[$0.name]?.contains(p)==true}) {
                return .channel(lane)
            }
        }
        guard showAxes,let lane=lanes.first(where:{$0.name==axisChannel}) else {return .waveform}
        let y=grid.y(min(lane.position+lane.height/2,max(lane.position-lane.height/2,lane.y(axisLevel))))
        if let hardware {
            guard hardware.setSteps != nil,p.x>=grid.x(1)-10,abs(p.y-y)<=16 else {return .waveform}
            let slope = -lane.division*Double(lane.divisions)/(lane.height*grid.height)
            let limits=(Double(hardware.limits.lowerBound)*2.5)...(Double(hardware.limits.upperBound)*2.5)
            return .hardwareLevel(lane.name,TriggerHandleMotion(origin:y,value:axisLevel,
                unitsPerPoint:slope,bounds:limits),
                grid.y(lane.position-lane.height/2)...grid.y(lane.position+lane.height/2))
        }
        if desk.frame.metadata.format=="live" {
            return p.x>=grid.x(1)-4 && abs(p.y-y)<=12 ? .level(lane):.waveform
        }
        if abs(p.y-y) <= (p.x >= grid.x(1)-14 ? 12:5), !desk.cursors || p.x >= grid.x(1)-14 {
            return .level(lane)
        }
        if abs(p.x-positionX(view,grid)) <= (p.y <= grid.top+6 ? 12:5), !desk.cursors || p.y <= grid.top+6 {
            return .position(view)
        }
        return .waveform
    }

    var body: some View {
        let native=Lane.make(desk)
        #if PXIE_NATIVE_DESK && os(macOS)
        let lanes=group?.lanes(native,desk:desk) ?? native
        #else
        let lanes=native
        #endif
        let view = desk.viewport
        let shift=desk.displayOffset,scale=desk.pendingTimeScale
        let selected = hover.flatMap { point -> Int? in
            let fraction=(point-shift)/scale
            return (0...1).contains(fraction) ? view.index(at:fraction):nil
        }
        VStack(spacing: 0) {
            GeometryReader { geometry in
                let grid = PlotGeometry(geometry.size)
                TimelineView(.animation(paused:motion == nil || reduceMotion || !desk.stacked)) { _ in
                    let now=ProcessInfo.processInfo.systemUptime
                    Canvas { context, _ in
                        var displayed=lanes
                        if let motion,desk.stacked,!reduceMotion {
                            for i in displayed.indices {
                                let lane=lanes[i]
                                displayed[i].position=motion.position(lane.name,to:lane.position,at:now)
                            }
                        }
                        draw(&context, grid, view, displayed, selected)
                    }
                }
                .overlay {
                    if let hardware {
                        switch axisDrag {
                        case .hardwareLevel(_,let motion,let range):
                            TriggerFeedback(pointer:pointer,motion:motion,grid:grid,axes:hardware,verticalRange:range)
                        case .hardwarePosition(let motion):
                            TriggerFeedback(pointer:pointer,motion:motion,grid:grid,axes:hardware,verticalRange:nil)
                        default:EmptyView()
                        }
                    }
                }
                .task(id:motion?.start) {
                    guard let start=motion?.start else {return}
                    try? await Task.sleep(nanoseconds:UInt64(LaneMotion.duration*1e9))
                    if !Task.isCancelled,motion?.start==start {motion=nil}
                }
                .contentShape(Rectangle())
                .onContinuousHover { phase in
                    guard !movingLevel && !movingPosition else {return}
                    if case .active(let point) = phase, grid.rect.contains(point) { hover = grid.fraction(point) }
                    else { hover = nil }
                }
                .onChange(of:touchingPlot) {down in if !down {endAxisEdit()}}
                .gesture(DragGesture(minimumDistance: dragThreshold).updating($touchingPlot) {_,down,_ in if !down {down=true}}.onChanged { value in
                    #if os(iOS)
                    guard !pinching else {return}
                    pinch=nil
                    #endif
                    let target=axisDrag ?? dragTarget(value.startLocation,grid,lanes,view)
                    if axisDrag == nil {
                        axisDrag=target
                        switch target {
                        case .hardwareLevel,.hardwarePosition:hardware?.editing?(true)
                        default:break
                        }
                    }
                    switch target {
                    case .channel(let lane):
                        guard abs(value.translation.height)>2 || desk.vertical[lane.name]?.shift != nil else {return}
                        move(lane,by:value.translation.height,in:grid)
                        return
                    case .hardwareLevel:
                        if hover != nil {hover=nil}
                        pointer.delta=value.translation.height
                        return
                    case .hardwarePosition:
                        if hover != nil {hover=nil}
                        pointer.delta=value.translation.width
                        return
                    case .level(let lane):
                        guard lane.name==desk.triggerChannel else {return}
                        let level=lane.level(at:(value.location.y-grid.top)/grid.height)
                        if let limits=desk.triggerLevelRange {
                            desk.trigger.level=min(limits.upperBound,max(limits.lowerBound,level))
                        } else {desk.trigger.level=level}
                        return
                    case .position(let origin):
                        if desk.frame.metadata.format=="live" {
                            desk.previewTriggerPosition(grid.fraction(value.location),handle:origin)
                            return
                        }
                        let index=origin.index(at:grid.fraction(value.location))
                        desk.trigger.position=Double(index-origin.bounds.lowerBound)/Double(max(1,origin.bounds.count-1))
                        return
                    case .waveform: break
                    }
                    let first = view.index(at: (grid.fraction(value.startLocation)-shift)/scale)
                    if desk.cursors {
                        if cursorA == nil { cursorA = abs(first - desk.a) <= abs(first - desk.b) }
                        let target = view.index(at: (grid.fraction(value.location)-shift)/scale)
                        if cursorA == true { desk.a = target } else { desk.b = target }
                    } else {
                        if dragStart == nil {
                            let dx=abs(value.translation.width),dy=abs(value.translation.height)
                            guard max(dx,dy)>3 else {return}
                            if dy>dx, let lane=lanes.first(where:{desk.stacked
                                ? abs(grid.y($0.position)-value.startLocation.y)<=grid.height*$0.height/2
                                : $0.name==desk.primary}) {
                                axisDrag = .channel(lane)
                                move(lane,by:value.translation.height,in:grid)
                                return
                            }
                        }
                        let origin = dragStart ?? desk.horizontalView
                        dragStart = origin
                        let delta = Int((value.translation.width / grid.width * Double(origin.range.count)).rounded())
                        var moved=origin
                        moved.set(first:origin.range.lowerBound-delta,count:origin.range.count)
                        if moved != desk.horizontalView {desk.moveHorizontal(moved)}
                    }
                }.onEnded { value in
                    switch axisDrag {
                    case .hardwareLevel(let name,let motion,_):
                        if let hardware,name==hardware.channel {
                            let steps=hardware.step(at:motion.sample(value.translation.height).setting)
                            if steps != hardware.steps {hardware.setSteps?(steps)}
                        }
                    case .hardwarePosition(let motion):
                        if let hardware,abs(value.translation.width)>=1 {
                            let position=hardware.position(at:motion.sample(value.translation.width).setting)
                            if position != hardware.position {hardware.setPosition?(position)}
                        }
                    case .position(let origin) where desk.frame.metadata.format=="live":
                        desk.previewTriggerPosition(grid.fraction(value.location),handle:origin)
                        desk.finishTriggerPosition()
                    case .level, .position:
                        desk.armed=true
                        desk.search(keepingView:true)
                    case .waveform:
                        if !desk.cursors,desk.stacked,abs(value.translation.width)<3,abs(value.translation.height)<3,
                           let lane=lanes.first(where:{abs(grid.y($0.position)-value.location.y) <= grid.height*$0.height/2}) {
                            pick(lane)
                        }
                    case .channel(let lane):
                        if abs(value.translation.height)<3 {pick(lane)}
                    default:break
                    }
                    endAxisEdit()
                    dragStart = nil; cursorA = nil; axisDrag=nil
                })
                .onDisappear {
                    #if os(iOS)
                    pinch=nil
                    #endif
                    if case .position=axisDrag {desk.finishTriggerPosition(cancel:true)}
                    endAxisEdit()
                    axisDrag=nil
                }
                #if os(iOS)
                .task(id:pinch != nil) {await animatePinch()}
                .simultaneousGesture(MagnifyGesture()
                    .updating($pinching) { _, active, _ in active=true }
                    .onChanged { value in
                        if case .position=axisDrag {desk.finishTriggerPosition(cancel:true)}
                        axisDrag=nil;dragStart=nil;cursorA=nil
                        magnify(value.magnification,ended:false,anchor:grid.fraction(value.startLocation))
                    }
                    .onEnded { value in
                        magnify(value.magnification,ended:true,anchor:grid.fraction(value.startLocation))
                    })
                .simultaneousGesture(taps(in:grid,lanes:lanes,view:view))
                .accessibilityElement()
                .accessibilityIdentifier("pad.waveform")
                #endif
                .accessibilityLabel(L("Time waveform, {0} samples", view.range.count))
            }
            #if os(iOS)
            ScrollView(.horizontal,showsIndicators:false) {readout(selected,lanes).fixedSize()}
                .frame(height:34).scrollBounceBehavior(.basedOnSize,axes:.horizontal)
            #elseif PXIE_NATIVE_DESK && os(macOS)
            if lanes.contains(where:{$0.physical != nil}) {
                GeometryReader { proxy in
                    ScrollView(.horizontal,showsIndicators:false) {
                        readout(selected,lanes,available:proxy.size.width).fixedSize()
                    }
                }.frame(height:34)
            } else {readout(selected,lanes)}
            #else
            readout(selected,lanes)
            #endif
            Overview(desk: desk, lanes: native).frame(height: 38).padding(.horizontal, 15).padding(.bottom, 12)
        }
    }

    private func draw(_ context: inout GraphicsContext, _ g: PlotGeometry,
                      _ view: ScopeViewport, _ lanes: [Lane], _ selected: Int?) {
        let range = view.range
        let reference=desk.bufferReferenceIndex
        let guide=desk.sdShowHardwareTrigger ? desk.sdHardwareGuide:nil
        let marks=guide != nil && (desk.sdStepView || desk.frame.metadata.format==AnalogCapture.marker) ? (desk.sdRecording?.stepMarks(in:desk.frame) ?? []):[]
        let rows = desk.stacked ? (lanes.first?.divisions ?? 2) * lanes.count : 8
        g.grid(&context, rows: max(1, rows))
        let count = max(1, range.count - 1)
        let shift=desk.displayOffset,scale=desk.pendingTimeScale
        let waveformRect=CGRect(x:g.x(shift),y:g.top,width:g.width*scale,height:g.height)
        func x(_ i: Int) -> CGFloat { g.x(Double(i - range.lowerBound) / Double(count)*scale+shift) }
        let gridTicks=desk.bufferSpan != nil && count%10==0 && g.width>=625 && !desk.sdTDCOrigin
        let tickLimit = desk.xValue(range.upperBound-1).count > 10 ? max(1,Int(g.width/125)-1):10
        let ticks = min(gridTicks ? 10:5,range.count-1,tickLimit)
        for k in 0...ticks {
            let fraction=Double(k)/Double(max(1,ticks))
            let i=range.lowerBound+Int(((fraction-shift)*Double(count)/scale).rounded())
            g.label(desk.xValue(i), g.x(fraction), g.y(1) + 14, &context,
                    anchor: k == ticks && k > 0 ? .trailing : k == 0 ? .leading : .center)
        }
        if desk.cursors {
            let left = max(g.left, x(min(desk.a, desk.b))), right = min(g.x(1), x(max(desk.a, desk.b)))
            if right > left {
                context.fill(Path(CGRect(x: left, y: g.top, width: right - left, height: g.height)),
                             with: .color(DeskColor.blue.opacity(0.07)))
            }
        }
        let boxes=desk.stacked ? [:] : Lane.overlayLabels(lanes,in:g)
        for lane in lanes {
            let box=boxes[lane.name]
            let baseline=g.y(lane.y(lane.center))
            let middle=box?.midY ?? baseline
            let small=(box?.height ?? g.height*lane.height)<32
            if let box {
                let active=lane.name==desk.primary
                let badge=Path(roundedRect:box.insetBy(dx:2,dy:1.5),cornerRadius:5)
                context.fill(badge,with:.color(lane.color.opacity(active ? 0.16:0.045)))
                context.stroke(badge,with:.color(lane.color.opacity(active ? 0.8:0.22)),lineWidth:1)
                if abs(middle-baseline)>1 {
                    var connector=Path()
                    connector.move(to:CGPoint(x:g.left-2,y:middle))
                    connector.addLine(to:CGPoint(x:g.left+8,y:baseline))
                    context.stroke(connector,with:.color(lane.color.opacity(0.7)),lineWidth:1)
                }
            }
            do {
                // Keep rate and bin width in the legend and exported names.
                // The fixed plot gutter fits only the two lane identifiers.
                let stream = ScopeFrame.streamPairDivisor(for:[lane.name]) != nil ||
                    ScopeFrame.streamMeanSpec(for:[lane.name]) != nil
                let title=title(lane)
                let axisName = stream && title.count>7 ? String(title.prefix(7)):title
                g.label(axisName, g.left - 8, small ? middle : middle - 8, &context, anchor: .trailing,
                        color: lane.color, size: lane.name.count >= 7 ? 10 : 11, weight: .bold)
                if !small {
                    let offset = lane.center
                    let caption = lane.remote ? reading(lane,nil) :
                        desk.adcScale(lane.name)?.axisText(offset,preference) ?? compact(offset,desk.page.unit(lane.name),digits:3)
                    let label=context.resolve(Text(verbatim:caption).font(mono(9)).foregroundColor(DeskColor.muted))
                    let width=label.measure(in:CGSize(width:CGFloat.greatestFiniteMagnitude,height:20)).width
                    var axisContext=context
                    axisContext.translateBy(x:g.left-8,y:middle+8)
                    let scale=min(1,(g.left-12)/max(1,width))
                    axisContext.scaleBy(x:scale,y:scale)
                    axisContext.draw(label,at:.zero,anchor:.trailing)
                }
                var axis = Path()
                axis.move(to: CGPoint(x: g.left, y: baseline))
                axis.addLine(to: CGPoint(x: g.x(1), y: baseline))
                context.stroke(axis, with: .color(lane.color.opacity(0.21)), style: StrokeStyle(lineWidth: 1, dash: [2, 5]))
            }
            #if PXIE_NATIVE_DESK && os(macOS)
            if lane.remote {
                if let group,let key=lane.physical,let window=group.peers.grid?.display {
                    group.peers.lines[key]?.draw(&context,g,lane,window:window)
                }
                continue
            }
            #endif
            let path = lane.path(range,waveformRect,visible:g.rect)
            var trace = context
            let clip = CGRect(x: g.left, y: g.y(lane.position - lane.height / 2),
                              width: g.width, height: g.height * lane.height)
            if desk.stacked && lane.name==desk.primary {
                trace.fill(Path(clip),with:.color(lane.color.opacity(0.035)))
                trace.fill(Path(CGRect(x:g.left-3,y:clip.minY,width:3,height:clip.height)),with:.color(lane.color))
            }
            trace.clip(to: Path(clip))
            // Zooming out can expose both edges at once.
            if (desk.pendingPanOffset != 0 || scale != 1),let view=desk.historyView,
               let mini=desk.memoryOverview?.traces[lane.name] {
                let strips=[(g.left,min(g.x(1),waveformRect.minX)),(max(g.left,waveformRect.maxX),g.x(1))]
                for (left,right) in strips where right>left {
                    var preview=trace
                    preview.clip(to:Path(CGRect(x:left,y:clip.minY,width:right-left,height:clip.height)))
                    let scale=g.width/Double(view.range.count)
                    let start=g.left+Double(desk.overviewShiftSamples-view.range.lowerBound)*scale
                    let bounds=CGRect(x:start,y:g.top,width:Double(view.bounds.count)*scale,height:g.height)
                    preview.stroke(lane.path(mini.samples.indices,bounds,using:mini,visible:g.rect),
                                   with:.color(lane.color.opacity(0.65)),lineWidth:1)
                }
            }
            if let width = desk.frame.peakWidth, lane.name != "M" {
                let (band, limits) = lane.peaks(range, width: width, rect: g.rect)
                trace.fill(band, with: .color(lane.color.opacity(0.23)))
                trace.stroke(limits, with: .color(lane.color.opacity(0.8)), lineWidth: 1.15)
            }
            if let summary=desk.page.moments[lane.name] {
                var peaks=Path()
                let columns=min(range.count,max(1,Int(g.width)))
                for column in 0..<columns {
                    let first=range.lowerBound+column*range.count/columns
                    let last=range.lowerBound+(column+1)*range.count/columns
                    var low:Int16=511,high:Int16 = -512
                    for t in summary.tiles[first..<last] {
                        low=min(low,summary.second ? t.lo1:t.lo0)
                        high=max(high,summary.second ? t.hi1:t.hi0)
                    }
                    let u=g.x((Double(column)+0.5)/Double(columns)*scale+shift)
                    peaks.move(to:CGPoint(x:u,y:g.y(lane.y(Double(low)*summary.gain+summary.zero))))
                    peaks.addLine(to:CGPoint(x:u,y:g.y(lane.y(Double(high)*summary.gain+summary.zero))))
                }
                trace.stroke(peaks,with:.color(lane.color.opacity(0.65)),lineWidth:1.2)
            }
            if lane.name == desk.primary, let ref = desk.activeReference, ref.frame.count >= range.upperBound {
                trace.stroke(lane.path(range, waveformRect, using: ref.index,visible:g.rect), with: .color(DeskColor.ink.opacity(0.78)),
                             style: StrokeStyle(lineWidth: 1.35, dash: [6, 4]))
                g.label("REF " + desk.inputLabel(ref.name,source:ref.frame), g.x(1), 8, &context, anchor: .trailing, color: DeskColor.ink, size: 10)
            }
            if let band=guide?.band,band.channels.contains(lane.name) {
                // Render only the selected analog input. Both levels follow
                // the same zoom, shift and clip as that input's ADC trace.
                let tint=desk.liveReferenceGuide == nil ? DeskColor.accent:DeskColor.amber
                let fire=g.y(lane.y(band.active)),reset=g.y(lane.y(band.rearm))
                let zone=CGRect(x:g.left,y:min(fire,reset),width:g.width,height:abs(fire-reset)).intersection(clip)
                if !zone.isNull && zone.height>=1 {
                    trace.fill(Path(zone),with:.color(tint.opacity(0.065)))
                }
                for (y,isEdge) in [(fire,true),(reset,false)] where y>=clip.minY && y<=clip.maxY {
                    var line=Path()
                    line.move(to:CGPoint(x:g.left,y:y))
                    line.addLine(to:CGPoint(x:g.x(1),y:y))
                    let style=StrokeStyle(lineWidth:isEdge ? 1.1:1,dash:isEdge ? []:[2,4])
                    trace.stroke(line,with:.color(tint.opacity(isEdge ? 0.8:0.66)),style:style)
                }
            }
            if showAxes && !movingLevel && lane.name == axisChannel {
                let y = min(clip.maxY,max(clip.minY,g.y(lane.y(axisLevel))))
                var line = Path()
                line.move(to: CGPoint(x: g.left, y: y))
                line.addLine(to: CGPoint(x: g.x(1), y: y))
                trace.stroke(line, with: .color(DeskColor.amber.opacity(0.7)), style: StrokeStyle(lineWidth: 1, dash: [5, 4]))
                let box=CGRect(x:g.x(1)-4,y:y-8,width:23,height:16)
                context.fill(Path(roundedRect:box,cornerRadius:4),with:.color(DeskColor.amber))
                g.label(hardware != nil && hardware?.setSteps == nil ? "T":"↕",box.midX,y,&context,color:DeskColor.background,size:13,weight:.bold)
                if case .level = axisDrag {
                    g.label(desk.amplitude(desk.trigger.level,lane.name),g.x(1)-10,y-11,&context,anchor:.trailing,color:DeskColor.amber,size:12,weight:.bold)
                }
            }
            trace.stroke(path, with: .color(lane.color.opacity(0.10)), lineWidth: 3.5)
            trace.stroke(path, with: .color(lane.color), lineWidth: lane.name == desk.primary ? 1.55 : 1.25)
            for mark in marks where mark.channel==lane.name &&
                mark.index>=Double(range.lowerBound) && mark.index<=Double(range.upperBound-1) {
                let u=g.x((mark.index-Double(range.lowerBound))/Double(count)),v=g.y(lane.y(mark.code))
                var symbol=Path()
                let tint:Color
                switch mark.kind {
                case .start,.finish:
                    symbol.addRect(CGRect(x:u-1.5,y:v-6,width:3,height:12))
                    tint=DeskColor.amber
                case .half:
                    symbol.addEllipse(in:CGRect(x:u-4,y:v-4,width:8,height:8))
                    tint=DeskColor.amber
                case .threshold:
                    symbol.move(to:CGPoint(x:u-5,y:v))
                    symbol.addLine(to:CGPoint(x:u,y:v-5))
                    symbol.addLine(to:CGPoint(x:u+5,y:v))
                    symbol.addLine(to:CGPoint(x:u,y:v+5))
                    symbol.closeSubpath()
                    tint=DeskColor.ink
                }
                trace.fill(symbol,with:.color(DeskColor.well))
                trace.stroke(symbol,with:.color(tint),lineWidth:1.6)
            }
            if range.count<=64 || (reference != nil && range.count<=512 && g.width>=5*CGFloat(count)) {
                for i in range {
                    let y = g.y(lane.y(lane.index.samples[i]))
                    trace.fill(Path(ellipseIn: CGRect(x: x(i) - 2, y: y - 2, width: 4, height: 4)), with: .color(lane.color))
                }
            }
        }
        if let reference,range.contains(reference) {
            let u=x(reference)
            let tdc=guide?.fraction(in:range).map {g.x($0)}
            let nearHandle=desk.cursors && [desk.a,desk.b].contains {abs(x($0)-u)<16}
            // The orange mark is the group reference. Keep the fine TDC
            // marker legible if the two positions land on the same pixel.
            if tdc.map({abs($0-u)>3}) ?? true {
                g.rule(u,color:DeskColor.amber.opacity(0.74),&context,dashed:true)
                if !nearHandle && tdc==nil && (desk.activeReference==nil || g.x(1)-u>132) {
                    g.label("R",u,8,&context,color:DeskColor.amber,weight:.bold)
                }
            }
        }
        // A live hardware trigger has a single marker, drawn below.
        if desk.liveReferenceGuide==nil,let guide,let fraction=guide.fraction(in:range) {
            let u=g.x(fraction)
            g.rule(u,color:DeskColor.accent.opacity(0.9),&context)
            var tip=Path()
            tip.move(to:CGPoint(x:u-4,y:g.top))
            tip.addLine(to:CGPoint(x:u+4,y:g.top))
            tip.addLine(to:CGPoint(x:u,y:g.top+7))
            tip.closeSubpath()
            context.fill(tip,with:.color(DeskColor.accent))
            if g.width>=154 && g.height>=70 {
                let badge=g.referenceBadge(at:u,trigger:showAxes ? positionX(view,g):nil) { center in
                    let nearCursor=desk.cursors && [desk.a,desk.b].contains { abs(x($0)-center)<46 }
                    let nearEvent=desk.match.map { abs(x($0.index)-center)<46 } ?? false
                    return nearCursor || nearEvent || (desk.activeReference != nil && g.x(1)-center<120)
                }
                context.fill(Path(roundedRect:badge,cornerRadius:3),with:.color(DeskColor.well.opacity(0.90)))
                g.label("TDC "+guide.input+(guide.rising ? " ↑":" ↓"),badge.midX,badge.midY,&context,
                        color:DeskColor.accent,size:10,weight:.bold)
            }
        }
        if showAxes && !movingPosition {
            let u=positionX(view,g)
            if (g.left...g.x(1)).contains(u) {
                g.rule(u,color:DeskColor.amber,&context,dashed:true)
                let captured=desk.liveReferenceGuide.map {abs(desk.hardwareTriggerSample(axisPosition)-$0.edge)<1}
                if captured ?? (hardware == nil && desk.triggerPreview==nil && desk.alignedTriggerSample != nil) {
                    context.fill(Path(ellipseIn:CGRect(x:u-3,y:g.top,width:6,height:6)),with:.color(DeskColor.amber))
                }
                context.fill(Path(roundedRect:CGRect(x:u-15,y:0,width:30,height:16),cornerRadius:4),with:.color(DeskColor.amber))
                g.label(hardware != nil && hardware?.setPosition == nil ? "T":"↔T",u,8,&context,color:DeskColor.background,size:11,weight:.bold)
            } else {
                let left=u<g.left
                g.label(left ? "← T":"T →",left ? g.left+16:g.x(1)-16,8,&context,color:DeskColor.amber,weight:.bold)
            }
            switch axisDrag {
            case .position:
                g.label(String(format:"%.1f%%",axisPosition*100),min(g.x(1)-24,max(g.left+24,u)),g.top+12,&context,
                        color:DeskColor.amber,size:12,weight:.bold)
            default: break
            }
        } else if !showAxes,let event=desk.match,range.contains(event.index) {
            g.rule(x(event.index),color:DeskColor.amber,&context,dashed:true)
        }
        if desk.cursors {
            let handles = desk.a == desk.b ? [("A·B", desk.a)] : [("A", desk.a), ("B", desk.b)]
            for (label, i) in handles where range.contains(i) && x(i)>=g.left && x(i)<=g.x(1) {
                g.rule(x(i), color: DeskColor.blue, &context)
                g.label(label, x(i), 8, &context, color: DeskColor.blue, weight: .bold)
            }
        }
        if let selected {
            g.rule(x(selected), color: DeskColor.ink.opacity(0.65), &context, dashed: true)
            for lane in lanes {
                #if PXIE_NATIVE_DESK && os(macOS)
                if lane.remote {
                    if let group,let key=lane.physical,let grid=group.peers.grid,
                       let value=group.peers.lines[key]?.read(grid.time(selected)),value.first==value.last {
                        let v=lane.y(value.low)
                        if abs(v-lane.position)<=lane.height/2 {
                            context.fill(Path(ellipseIn:CGRect(x:x(selected)-3,y:g.y(v)-3,width:6,height:6)),with:.color(lane.color))
                        }
                    }
                    continue
                }
                #endif
                let v = lane.y(lane.index.samples[selected])
                if abs(v - lane.position) > lane.height / 2 { continue }
                context.fill(Path(ellipseIn: CGRect(x: x(selected) - 3, y: g.y(v) - 3, width: 6, height: 6)),
                             with: .color(lane.color))
            }
        }
    }

    private func readout(_ i: Int?, _ lanes: [Lane], available:CGFloat?=nil) -> some View {
        let slots=available != nil
        // The grouped strip scrolls as a whole. Keep one slot per physical
        // input, even when its units, precision or missing-value label change.
        let readings = !slots && lanes.count > 4 ? lanes.filter { $0.name == desk.primary || $0.name == desk.secondary } : lanes
        let steps=Int((Double(desk.viewport.range.count-1)/desk.pendingTimeScale).rounded())
        let timeScale=steps==0 ? L("Single point") : desk.duration(steps, per: 10) + "/div"
        return HStack(spacing: 15) {
            if let available,!desk.cursors,desk.frame.peakWidth==nil,desk.bufferSpan==nil {
                let primary=lanes.first {$0.name==desk.primary}
                let time=i.map {desk.xValue($0)} ?? timeScale
                let division=primary.map {reading($0,nil)} ?? "—"
                let columns=TimeReadoutColumns(width:available,count:readings.count)
                if columns.stacked {
                    VStack(alignment:.leading,spacing:0) {
                        Text(time)
                        Text(division).foregroundStyle(primary?.color ?? DeskColor.muted)
                    }.frame(width:105,alignment:.leading)
                } else {
                    Text(division).foregroundStyle(primary?.color ?? DeskColor.muted)
                        .frame(width:100,alignment:.leading)
                    Text(time).frame(width:105,alignment:.leading)
                }
                ForEach(readings,id:\.name) { lane in
                    let value=reading(lane,i)
                    HStack(spacing:6) {
                        Text(title(lane)).fixedSize()
                        Text(value).minimumScaleFactor(0.7).help(value)
                    }.frame(width:columns.channel,alignment:.leading).foregroundStyle(lane.color)
                }
                if let ref=desk.activeReference {
                    let value=i.flatMap {$0<ref.frame.count ? compact(ref.index.samples[$0],ref.frame.unit):nil}
                    Text("REF "+(value ?? "—")).frame(width:146,alignment:.leading)
                }
            } else if let i {
                if let lane = lanes.first(where: { $0.name == desk.primary }) {
                    Text(desk.divisionLabel(lane)).foregroundStyle(lane.color)
                        .frame(width:slots ? 100:nil,alignment:.leading)
                }
                Text(desk.xValue(i)).frame(width:slots ? 105:nil,alignment:.leading)
                if let width = desk.frame.peakWidth, desk.primary != "M", let index = desk.page.index(desk.primary) {
                    let first = i / width * width
                    let pair = index.extrema(first..<min(first + width, index.samples.count))
                    Group {
                        Text(desk.inputLabel(desk.primary) + "  " + desk.amplitude(index.samples[i],desk.primary))
                        Text("↓ " + desk.amplitude(index.samples[pair.low],desk.primary) + " @ " + desk.xValue(pair.low))
                        Text("↑ " + desk.amplitude(index.samples[pair.high],desk.primary) + " @ " + desk.xValue(pair.high))
                    }.foregroundStyle(DeskColor.trace(desk.primary))
                } else {
                    ForEach(readings, id: \.name) { lane in
                        Text(title(lane) + " " + reading(lane,i))
                            .frame(width:slots ? 202:nil,alignment:.leading)
                            .foregroundStyle(lane.color)
                    }
                }
                if let ref = desk.activeReference, i < ref.frame.count {
                    Text("REF " + compact(ref.index.samples[i], ref.frame.unit))
                }
            } else if desk.cursors {
                let delta = desk.b - desk.a
                Text("A " + desk.xValue(desk.a))
                Text("B " + desk.xValue(desk.b))
                Text("Δ " + desk.duration(delta)).foregroundStyle(DeskColor.blue)
                if let dt = desk.frame.intervalS, delta != 0 {
                    Text("1/|Δ| " + compact(1 / (dt * Double(abs(delta))), "Hz"))
                }
                if let column = desk.page.index(desk.primary)?.samples {
                    Text("Δ" + desk.inputLabel(desk.primary) + " " + desk.amplitude(column[desk.b] - column[desk.a],desk.primary,width:true))
                        .foregroundStyle(DeskColor.trace(desk.primary))
                }
            } else {
                Text(timeScale)
                    .frame(width:slots ? 110:nil,alignment:.leading)
                if desk.bufferSpan != nil {
                    ViewThatFits(in:.horizontal) {
                        Text(L("Nominal 400 ps · {0} points",desk.viewport.range.count)).fixedSize()
                        Text(verbatim:"400 ps · "+String(desk.viewport.range.count)).fixedSize()
                        Text(verbatim:"400 ps").fixedSize()
                    }
                    .foregroundStyle(DeskColor.accent)
                    .help(L("Nominal 400 ps · {0} points per input. Sample order and timebase are unverified.",desk.viewport.range.count))
                }
                ForEach(readings, id: \.name) { lane in
                    Text(title(lane) + " " + reading(lane,nil))
                        .frame(width:slots ? 146:nil,alignment:.leading)
                        .foregroundStyle(lane.color)
                }
            }
            Spacer(minLength: 0)
        }
        .lineLimit(1).minimumScaleFactor(0.75).font(mono(11)).padding(.horizontal, 16).frame(height: 34)
    }
}

struct Overview: View {
    @ObservedObject var desk: DeskModel
    let lanes: [Lane]

    var body: some View {
        let logical = desk.plot == .logic
        let view = logical ? desk.busView : desk.horizontalView
        let overview = logical ? nil:desk.memoryOverview
        let shift=overview == nil ? 0:desk.overviewShiftSamples
        GeometryReader { geo in
            Canvas { context, size in
                let step=size.width/CGFloat(view.bounds.count)
                let rect = CGRect(origin: .zero, size: size).insetBy(dx: 0, dy: 2)
                    .offsetBy(dx:CGFloat(shift)*step,dy:0)
                if let lane = lanes.first(where: { $0.name == (logical ? desk.logic.data : desk.primary) }) ?? lanes.first {
                    let index=overview?.traces[lane.name] ?? lane.index
                    let source=index.samples
                    // The requested analysis size may already be published
                    // while the previous preview still supplies the trace.
                    let range=overview == nil ? view.bounds.clamped(to:source.indices):source.indices
                    guard !range.isEmpty else {return}
                    let ext = index.extrema(range)
                    let mini = Lane(name: lane.name, index: index, color: lane.color,
                                    center: (source[ext.low] + source[ext.high]) * 0.5,
                                    division: max(1e-280, source[ext.high] - source[ext.low]) * 1.2,
                                    position: 0.5, height: 1, divisions: 1, shift: 0)
                    context.stroke(mini.path(range, rect), with: .color(lane.color.opacity(0.52)), lineWidth: 1)
                }
                if !logical,overview != nil {
                    var ticks=Path()
                    var last:CGFloat = -2
                    for hit in desk.historyEvents {
                        let x=CGFloat(hit.index+shift)*step
                        if x<0 || x>size.width {continue}
                        if x-last<2 {continue}
                        ticks.move(to:CGPoint(x:x,y:0))
                        ticks.addLine(to:CGPoint(x:x,y:5))
                        last=x
                    }
                    context.stroke(ticks,with:.color(DeskColor.amber),lineWidth:1.3)
                }
                let first = CGFloat(view.range.lowerBound - view.bounds.lowerBound) * step
                let box = CGRect(x: first, y: 0, width: max(3, step * CGFloat(view.range.count)), height: size.height)
                context.fill(Path(box), with: .color(DeskColor.accent.opacity(0.09)))
                context.stroke(Path(box.insetBy(dx: 0.5, dy: 0.5)), with: .color(DeskColor.accent.opacity(0.72)), lineWidth: 1)
                if !logical,overview != nil,let index=desk.deepOrigin?.place ?? desk.bufferTriggerMarker {
                    let x=CGFloat(index)*step
                    context.fill(Path(CGRect(x:x-1,y:0,width:2,height:size.height)),with:.color(DeskColor.amber))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance: 0).onChanged { value in
                let fraction = min(1, max(0, value.location.x / max(1, geo.size.width)))
                let first = Int((fraction * CGFloat(view.bounds.count)).rounded()) - view.range.count / 2
                if logical { desk.busView.set(first: view.bounds.lowerBound + first, count: view.range.count) }
                else {
                    var moved=view
                    moved.set(first:view.bounds.lowerBound+first,count:view.range.count)
                    if moved != view {desk.moveHorizontal(moved)}
                }
            })
        }
        .background(DeskColor.raised, in: RoundedRectangle(cornerRadius: 3))
        .clipShape(RoundedRectangle(cornerRadius: 3))
        .help(L("Drag the overview to move the current viewport."))
    }
}
