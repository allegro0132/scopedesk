#if PXIE_NATIVE_DESK && os(macOS)
import AppKit
import SwiftUI

/// A narrow overview of the whole record. The main workspace always uses
/// a contiguous, full-rate slice. No interpolated samples enter analysis.
struct DeskDeepBufferStatus:View {
    @ObservedObject var rx:DeskLiveReceiver
    var body:some View {
        VStack(alignment:.leading,spacing:8) {
            HStack {
                Text(L("Onboard memory")).fontWeight(.semibold)
                Spacer()
                Text(verbatim:"2 GiB · 2.5 GS/s").monospacedDigit()
                Button {chooseRecord()} label:{Image(systemName:"folder")}
                    .buttonStyle(.plain).foregroundStyle(DeskColor.accent).disabled(rx.running)
                    .help(L("Open saved Buffer record…")).accessibilityLabel(L("Open saved Buffer record…"))
                    .accessibilityIdentifier("desk.buffer.open")
            }
            if rx.stopping {Text(L("Stopping…"))}
            else if let step=rx.deepProgress {
                switch step {
                case .armed:
                    Label(L("Waiting for one edge · 4 s"),systemImage:"waveform")
                case .reading(let n):
                    progress(L("Reading onboard memory"),n)
                case .checking(let n):
                    progress(L("Verifying saved data"),n)
                }
            } else if let capture=rx.deepCapture {
                HStack {
                    Label(rx.replayingDeep ? L("Replay · 2 GiB verified"):L("Full 2 GiB verified"),systemImage:"checkmark.circle.fill")
                        .foregroundStyle(DeskColor.accent)
                    Spacer()
                    Text(verbatim:"#\(capture.receipt.ordinal)").monospacedDigit()
                }
                let m=capture.receipt
                Text(verbatim:"CH \(m.input) \(m.rising ? "↑":"↓")  \(SenseChoice.text(mv:Double(m.levelSteps)*2.5)) mV · "+m.created.formatted(date:.numeric,time:.shortened))
                    .foregroundStyle(DeskColor.muted).lineLimit(1).minimumScaleFactor(0.8)
                overview(capture)
                HStack {
                    Button {rx.selectDeep(rx.deepFirst-DeepBuffer.detail)} label:{Image(systemName:"chevron.left")}
                        .disabled(rx.deepFirst==0).accessibilityLabel(L("Previous window"))
                    Button(L("Trigger point")) {rx.selectDeep(capture.triggerStart)}
                    Button {rx.selectDeep(rx.deepFirst+DeepBuffer.detail)} label:{Image(systemName:"chevron.right")}
                        .disabled(rx.deepFirst==DeepBuffer.points-DeepBuffer.detail).accessibilityLabel(L("Next window"))
                    Spacer()
                    Button {NSWorkspace.shared.activateFileViewerSelecting([capture.raw])} label:{
                        Image(systemName:"magnifyingglass")
                    }.accessibilityLabel(L("Show raw data in Finder")).help(L("Show raw data in Finder"))
                }.controlSize(.small)
                let milliseconds=(Double(rx.deepFirst+DeepBuffer.detail/2)-capture.receipt.triggerSample)/2.5e6
                let position=abs(milliseconds)<0.0000005 ? "0":String(format:"%+.6f",milliseconds)
                Text(L("Detail · {0} points · {1} ms",String(DeepBuffer.detail),position))
                    .foregroundStyle(DeskColor.muted).monospacedDigit()
            }
        }.font(.caption)
    }
    private func chooseRecord() {
        guard !rx.running else {return}
        let panel=NSOpenPanel()
        panel.canChooseDirectories=true
        panel.canChooseFiles=false
        panel.allowsMultipleSelection=false
        panel.message=L("Choose the Buffer folder containing capture.json and samples.i16le.")
        panel.directoryURL=try? SD200Plan.root().appendingPathComponent("Buffer",isDirectory:true)
        if panel.runModal() == .OK,let url=panel.url {rx.openDeep(url)}
    }
    private func progress(_ caption:String,_ value:Int)->some View {
        VStack(spacing:4) {
            HStack {Text(verbatim:caption);Spacer();Text(verbatim:"\(value*100/DeepBuffer.bytes)%").monospacedDigit()}
            ProgressView(value:Double(value),total:Double(DeepBuffer.bytes)).progressViewStyle(.linear)
        }
    }
    private func overview(_ record:DeepBuffer.Capture)->some View {
        let span=L("Full record · input Vpp · CH 0 {0} mV · CH 1 {1} mV",
                   String(format:"%.2f",record.inputSpanMV(0)),String(format:"%.2f",record.inputSpanMV(1)))
        return GeometryReader {geometry in
            Canvas {ctx,size in
                let width=max(1,Int(size.width)),n=record.envelope.count
                guard n>0 else {return}
                for ch in 0...1 {
                    let y0=size.height*(ch==0 ? 0.25:0.75)
                    var path=Path()
                    for x in 0..<width {
                        let start=x*n/width,stop=min(n,max(start+1,(x+1)*n/width))
                        var lo=Int16.max,hi=Int16.min
                        for k in start..<stop {
                            let v=record.envelope[k].bounds(ch)
                            lo=min(lo,v.0)
                            hi=max(hi,v.1)
                        }
                        let scale=size.height/2150
                        path.move(to:CGPoint(x:CGFloat(x),y:y0-CGFloat(hi)*scale-0.5))
                        path.addLine(to:CGPoint(x:CGFloat(x),y:y0-CGFloat(lo)*scale+0.5))
                    }
                    ctx.stroke(path,with:.color(DeskColor.trace("A\(ch)")),lineWidth:1)
                }
                let origin=record.receipt.triggerSample/Double(DeepBuffer.points)
                let cursor=Double(rx.deepFirst+DeepBuffer.detail/2)/Double(DeepBuffer.points)
                for (fraction,color) in [(origin,DeskColor.amber),(cursor,DeskColor.accent)] {
                    let x=CGFloat(fraction)*size.width
                    ctx.fill(Path(CGRect(x:x-1,y:0,width:2,height:size.height)),with:.color(color))
                }
            }
            .contentShape(Rectangle())
            .gesture(DragGesture(minimumDistance:0).onChanged {value in
                let fraction=min(1,max(0,value.location.x/max(1,geometry.size.width)))
                rx.selectDeep(Int(fraction*CGFloat(DeepBuffer.points))-DeepBuffer.detail/2)
            })
        }
        .frame(height:72)
        .background(Color.black.opacity(0.22),in:RoundedRectangle(cornerRadius:5))
        .help(span+"\n"+L("Drag across the full record to inspect a window at 2.5 GS/s."))
        .accessibilityLabel(L("Full record"))
        .accessibilityValue(span)
        .accessibilityIdentifier("desk.buffer.overview")
    }
}
#endif
