import SwiftUI

/// Each row has a separate local zero. Blank parts of the plot mean
/// unsaved groups, without making an assumption about rearm latency.
struct SD200SavedWindowsView:View {
    let report:SD200SavedWindows
    let selected:String
    let jump:(String)->Void
    @State private var expanded:Bool

    init(_ report:SD200SavedWindows, selected:String, expanded:Bool=false, jump:@escaping (String)->Void) {
        self.report=report
        self.selected=selected
        self.jump=jump
        _expanded=State(initialValue:expanded)
    }

    private func time(_ groups:Int)->String {
        let ms=Double(groups)*Double(report.nominalGroupPS)/1e9
        return ms.formatted(.number.precision(.fractionLength(0...7)))+" ms"
    }

    private func plot(_ row:SD200SavedWindows.Card, tint:Color)->some View {
        GeometryReader { geo in
            Canvas { ctx,size in
                let w=Double(size.width),h=Double(size.height)
                guard w>1,h>18 else {return}
                func x(_ group:Int)->Double {Double(group)/Double(row.spanGroups)*w}
                for i in 1..<8 {
                    let r=CGRect(x:w*Double(i)/8,y:5,width:0.6,height:h-10)
                    ctx.fill(Path(r),with:.color(DeskColor.line))
                }
                for e in row.records {
                    let focus=e.section==selected
                    let width=x(e.endGroupExclusive)-x(e.firstGroup)
                    let left=x(e.firstGroup)
                    let rect=CGRect(x:left,y:9,width:width,height:h-18)
                    let region=Path(roundedRect:rect,cornerRadius:min(2,width/4))
                    let marker=x(e.referenceGroup)
                    let opacity:Double=focus ? 1:(width<5 ? 0.86:0.58)
                    ctx.fill(region,with:.color(tint.opacity(opacity)))
                    // Never let a dark reference tick obscure a short
                    // window. For sparse trains, mark the reference above
                    // the proportional bar and keep the whole bar visible.
                    if width>=5 {
                        let dark=Path(CGRect(x:marker-0.5,y:9,width:1,height:h-18))
                        ctx.fill(dark,with:.color(DeskColor.well.opacity(0.86)))
                    } else {
                        let tip=min(w-1.6,max(1.6,marker))
                        if !focus {
                            let dot=Path(ellipseIn:CGRect(x:tip-1.6,y:3,width:3.2,height:3.2))
                            ctx.fill(dot,with:.color(tint))
                        }
                        if width<1 {
                            let pin=Path(CGRect(x:tip-0.5,y:8,width:1,height:6))
                            ctx.fill(pin,with:.color(tint))
                        }
                    }
                    if focus {
                        let mark=Path { p in
                            let centre=min(w-4,max(4,marker))
                            p.move(to:CGPoint(x:centre-4,y:1))
                            p.addLine(to:CGPoint(x:centre+4,y:1))
                            p.addLine(to:CGPoint(x:marker,y:7))
                            p.closeSubpath()
                        }
                        ctx.fill(mark,with:.color(DeskColor.ink))
                        let underline=max(6,width)
                        let origin=min(w-underline,max(0,left+(width-underline)/2))
                        ctx.fill(Path(CGRect(x:origin,y:h-6,width:underline,height:2)),with:.color(tint))
                    }
                }
            }.background(DeskColor.well)
             .contentShape(Rectangle())
             .gesture(DragGesture(minimumDistance:0).onEnded { point in
                 guard geo.size.width>0,
                       let name=row.nearest(Double(point.location.x/geo.size.width)),name != selected else {return}
                 jump(name)
             })
             .accessibilityElement(children:.ignore)
             .accessibilityLabel(L("Saved windows on card {0}",row.card))
             .accessibilityValue(L("Record {0}",selected))
             .accessibilityAdjustableAction { direction in
                 guard let index=row.records.firstIndex(where:{$0.section==selected}) else {return}
                 let next=index+(direction == .increment ? 1:-1)
                 if row.records.indices.contains(next) {jump(row.records[next].section)}
             }
        }.frame(height:43)
    }

    @ViewBuilder private func card(_ row:SD200SavedWindows.Card)->some View {
        let tint=row.card=="A" ? DeskColor.accent:DeskColor.blue
        let percent=(Double(row.savedGroups)/Double(row.spanGroups)).formatted(
            .percent.precision(.fractionLength(1)))
        VStack(alignment:.leading,spacing:4) {
            HStack {
                Text(verbatim:row.card).font(mono(12)).foregroundStyle(tint)
                Text(L("{0} covered",percent)).foregroundStyle(DeskColor.ink)
                Spacer()
                Text(L("Span · {0}",time(row.spanGroups)))
                    .lineLimit(1).minimumScaleFactor(0.78).foregroundStyle(DeskColor.muted)
            }
            plot(row,tint:tint)
            if let record=row.records.first(where:{$0.section==selected}) {
                HStack {
                    Text(verbatim:selected).foregroundStyle(tint)
                    Text(verbatim:time(record.firstGroup)+" – "+time(record.endGroupExclusive))
                        .lineLimit(1).minimumScaleFactor(0.78).textSelection(.enabled)
                }
                if let gap=record.gapBeforeGroups {
                    Text(L("Gap before this record · {0}",time(gap)))
                        .foregroundStyle(DeskColor.muted)
                }
            }
        }.font(mono(11)).fixedSize(horizontal:false,vertical:true)
    }

    var body:some View {
        DisclosureGroup(isExpanded:$expanded) {
            VStack(alignment:.leading,spacing:10) {
                if report.source != "directDMA" {
                    Text(L("SD200 simulation")).font(mono(11)).foregroundStyle(DeskColor.amber)
                }
                if let limit=report.waitLimitUS,let observed=report.observedUS {
                    Text(L("Edge wait · {0} of {1} µs",observed,limit)).font(mono(11))
                }
                if let hold=report.cards.first?.holdoffTicks, hold>0 {
                    Text(L("Trigger holdoff · {0} µs",hold*4/625)).font(mono(11))
                }
                ForEach(report.cards,id:\.card) { row in
                    card(row)
                }
                DeskHint(L("Choose a bar to open its reference. Gaps are outside the saved windows. Each card starts at its first saved group and uses the nominal clock."))
            }.padding(.vertical,5)
        } label: {
            Label(L("Saved windows · {0}",report.cards.first?.records.count ?? 0),systemImage:"chart.bar.xaxis")
        }
    }
}
