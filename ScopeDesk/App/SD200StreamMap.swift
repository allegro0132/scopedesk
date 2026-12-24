import SwiftUI

/// The envelope shows all retained groups on this card. Changing the page
/// still goes through the recording reader, including its frame hash check.
struct SD200StreamMap: View {
    @AppStorage(TriggerScale.Unit.key) private var preference = TriggerScale.Unit.millivolts
    let map: RingOverview
    let number: Int
    let scales: [CenteredLevels.Scale]?
    let jump: (Int) -> Void
    @State private var channel = 0
    @State private var expanded: Bool

    init(_ map: RingOverview, page: Int, scales: [CenteredLevels.Scale]? = nil,
         expanded: Bool = true, jump: @escaping (Int) -> Void) {
        self.map=map
        self.number=page
        self.scales=scales
        self.jump=jump
        _expanded=State(initialValue:expanded)
    }

    private var paired: Bool { map.samplesPerGroup == 2 }
    private var tint: Color { DeskColor.trace(map.card+"L"+String(channel)) }
    private var scale: CenteredLevels.Scale? {
        guard paired,let scales,scales.count==2,scales[channel].input==channel,
              scales[channel].columns==map.columns[channel] else { return nil }
        return scales[channel]
    }
    private var units:TriggerScale { TriggerScale(calibration:scale,estimated:false) }
    private func value(_ sample: Double) -> String {
        compact(units.conversion(units.resolved(preference)).display(sample),digits:5)
    }

    private func plot(_ focus: RingOverview.Page, _ markers: RingOverview.Markers) -> some View {
        let index=channel, color=tint, pages=map.pages
        let bottom=Double(pages[markers.lowestPage-1].bands[index].low)
        let top=Double(pages[markers.highestPage-1].bands[index].high)
        let span=max(1,top-bottom), middle=(top+bottom)/2
        let groups=Double(map.groups)
        return GeometryReader { geo in
            Canvas { context,size in
                let w=Double(size.width), h=Double(size.height)
                func x(_ group:Int)->Double {Double(group)/groups*w}
                func y(_ code:Double)->Double {h/2-(code-middle)/span*(h-18)}
                for j in 1...3 {
                    context.fill(Path(CGRect(x:w*Double(j)/4,y:0,width:1,height:h)),with:.color(DeskColor.line))
                }
                if bottom<0 && top>0 {
                    context.fill(Path(CGRect(x:0,y:y(0),width:w,height:1)),with:.color(DeskColor.muted.opacity(0.45)))
                }
                var bands=Path(), means=Path(), rails=Path(), turns=Path()
                for p in pages {
                    let left=x(p.firstGroup), right=x(p.end), b=p.bands[index]
                    let center=(left+right)/2
                    let high=y(Double(b.high)), low=y(Double(b.low))
                    bands.addRect(CGRect(x:left,y:high,width:max(0.8,right-left),height:max(1,low-high)))
                    let v=CGPoint(x:center,y:y(p.mean(index)))
                    if p.number==1 {means.move(to:v)} else {means.addLine(to:v)}
                    if p.crossesBoundary {
                        turns.addRect(CGRect(x:center-0.7,y:0,width:1.4,height:h))
                    }
                    if b.atHighRail>0 {rails.addRect(CGRect(x:left,y:1,width:max(2,right-left),height:4))}
                    if b.atLowRail>0 {rails.addRect(CGRect(x:left,y:h-5,width:max(2,right-left),height:4))}
                }
                context.fill(bands,with:.color(color.opacity(0.34)))
                context.stroke(means,with:.color(color),lineWidth:1.3)
                context.fill(turns,with:.color(DeskColor.blue))
                context.fill(rails,with:.color(DeskColor.amber))
                let width=max(3,x(focus.groups))
                let start=min(w-width,max(0,x(focus.firstGroup+focus.groups/2)-width/2))
                let cursor=Path(CGRect(x:start+0.5,y:0.5,width:max(1,width-1),height:h-1))
                context.fill(cursor,with:.color(.white.opacity(0.1)))
                context.stroke(cursor,with:.color(.white),lineWidth:1)
            }
            .background(DeskColor.well)
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onEnded { event in
                guard geo.size.width>0 else {return}
                let fraction=Double(event.location.x/geo.size.width)
                if let target=map.page(at:fraction),target != number {jump(target)}
            })
            .accessibilityLabel(L("Choose a page on the complete stream"))
        }
        .frame(height:78)
    }

    private func mark(_ label: String, _ target: Int) -> some View {
        Button {if number != target {jump(target)}} label: {
            VStack(spacing:2) {
                Text(label)
                Text(L("Page {0}",target)).font(mono(10))
            }.frame(maxWidth:.infinity).contentShape(Rectangle())
        }.buttonStyle(.plain)
            .padding(.vertical,4)
            .background(number==target ? tint.opacity(0.13):DeskColor.raised,in:RoundedRectangle(cornerRadius:6))
            .foregroundStyle(number==target ? tint:DeskColor.ink)
    }

    var body: some View {
        if map.pages.indices.contains(number-1),map.channels.indices.contains(channel) {
            let page=map.pages[number-1], marker=map.channels[channel], b=page.bands[channel]
            let turns=map.boundaryPages.count
            DisclosureGroup(L("Complete stream · {0}",map.card),isExpanded:$expanded) {
                VStack(alignment:.leading,spacing:6) {
                    HStack(spacing:3) {
                        ForEach(map.channels.indices,id:\.self) { i in
                            let label=paired ? L("Input {0}",i):"L"+String(i)
                            let color=DeskColor.trace(map.card+"L"+String(i))
                            Button {channel=i} label: {
                                HStack(spacing:5) {
                                    Circle().fill(color).frame(width:6,height:6)
                                    Text(label).font(mono(11,.medium))
                                }.padding(.vertical,5).frame(maxWidth:.infinity)
                                    .background(channel==i ? color.opacity(0.17):DeskColor.raised,
                                                in:RoundedRectangle(cornerRadius:5))
                                    .foregroundStyle(channel==i ? color:DeskColor.ink)
                                    .contentShape(Rectangle())
                            }.buttonStyle(.plain)
                                .accessibilityAddTraits(channel==i ? .isSelected:[])
                        }
                    }
                    HStack {
                        Text(L("Page {0}",page.number)).foregroundStyle(tint)
                        Spacer()
                        Text(units.resolved(preference).rawValue)
                    }.font(mono(11))
                    plot(page,marker)
                    let range=L("Range {0} … {1}",value(Double(b.low)),value(Double(b.high)))
                    let mean=L("Mean {0}",value(page.mean(channel)))
                    ViewThatFits(in:.horizontal) {
                        HStack(spacing:4) {Text(range);Spacer(minLength:4);Text(mean)}
                        VStack(alignment:.leading,spacing:2) {Text(range);Text(mean)}
                    }.font(mono(10)).fixedSize(horizontal:false,vertical:true)
                    Text(L("Groups {0}–{1}",page.firstGroup,page.end-1))
                        .font(mono(10)).foregroundStyle(.secondary)
                    HStack(spacing:4) {
                        mark(L("Lowest"),marker.lowestPage)
                        mark(L("Highest"),marker.highestPage)
                        mark(L("Largest p-p"),marker.widestPage)
                    }.controlSize(.small)
                    if !marker.railPages.isEmpty {
                        Button(L("At ADC limits · {0} pages",marker.railPages.count)) {
                            if let n=marker.nextRail(after:number) {jump(n)}
                        }.tint(DeskColor.amber).disabled(marker.nextRail(after:number)==nil)
                        Text(L("This page · {0} at −512 · {1} at +511",b.atLowRail,b.atHighRail)).font(mono(10))
                    }
                    if turns>0 {
                        Button(L("Buffer boundaries · {0} pages",turns)) {
                            if let n=map.nextBoundary(after:number) {jump(n)}
                        }.tint(DeskColor.blue).disabled(map.nextBoundary(after:number)==nil)
                    }
                    DeskHint(L("Tap to open a page. The band and mean include every code. White marks the current page."))
                    if turns>0 || !marker.railPages.isEmpty {
                        DeskHint(L("Blue marks buffer boundaries. Orange marks samples at an ADC limit."))
                    }
                }.padding(.top,4)
            }
        }
    }
}
