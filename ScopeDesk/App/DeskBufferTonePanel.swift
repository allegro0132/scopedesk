import SwiftUI

struct DeskBufferToneButton:View {
    let recording:SD200Recording
    @State private var show=false
    var body:some View {
        Button {show=true} label:{Image(systemName:"waveform.path")}
            .accessibilityLabel(L("Compare sine amplitudes"))
            .help(L("Compare sine amplitudes in two segments of this recording."))
            .sheet(isPresented:$show) {DeskBufferTonePanel(recording:recording)}
    }
}

struct DeskBufferTonePanel:View {
    let recording:SD200Recording
    @Environment(\.dismiss) private var dismiss
    @State private var reference:Int
    @State private var comparison:Int
    @State private var result:DeskBufferTones.Report?
    @State private var job:UUID?
    @State private var completed=0
    @State private var failed=false

    init(recording:SD200Recording) {
        self.recording=recording
        _reference=State(initialValue:0)
        _comparison=State(initialValue:max(1,recording.sections.firstIndex(of:recording.section) ?? 1))
    }

    private func picker(_ title:String,_ index:Binding<Int>,excluding:Int) -> some View {
        Picker(title,selection:index) {
            ForEach(recording.sections.indices,id:\.self) { n in
                Text(L("Segment {0}",n+1)).tag(n).disabled(n==excluding)
            }
        }.frame(maxWidth:215).disabled(job != nil)
    }

    var body:some View {
        VStack(alignment:.leading,spacing:15) {
            HStack {
                Label(L("Compare sine amplitudes"),systemImage:"waveform.path")
                    .font(.system(size:18,weight:.semibold))
                Spacer()
                Text(L("Recording only")).foregroundStyle(DeskColor.muted)
                Button(L("Done")) {job=nil;dismiss()}.keyboardShortcut(.cancelAction)
            }
            Text(L("Select two steady sine signals from the same input. A frequency response comparison assumes equal source amplitudes at the input."))
                .fixedSize(horizontal:false,vertical:true).foregroundStyle(DeskColor.muted)
            HStack(spacing:12) {
                picker(L("Reference tone"),$reference,excluding:comparison)
                Button {
                    let old=reference;reference=comparison;comparison=old;result=nil
                } label:{Image(systemName:"arrow.left.arrow.right")}
                    .disabled(job != nil).help(L("Swap segments"))
                picker(L("Compare"),$comparison,excluding:reference)
                Spacer()
                if job != nil {
                    Button(L("Cancel")) {job=nil}
                } else {
                    Button(L("Measure tones")) {
                        result=nil;failed=false;completed=0;job=UUID()
                    }.buttonStyle(.borderedProminent).disabled(reference==comparison)
                }
            }
            .onChange(of:reference) {_ in result=nil;failed=false}
            .onChange(of:comparison) {_ in result=nil;failed=false}
            Group {
                if job != nil {
                    VStack(spacing:12) {
                        ProgressView(value:Double(completed),total:Double(2*recording.pages))
                            .frame(width:360)
                        Text(completed==0 || completed==2*recording.pages ? L("Verifying the recording…"):
                                L("Fitting page {0} of {1}…",completed+1,recording.pages*2))
                    }
                } else if failed {
                    Label(L("Could not verify the recording. Reopen the original before measuring again."),
                          systemImage:"exclamationmark.triangle").foregroundStyle(DeskColor.amber)
                } else if let result,result.reference==reference,result.comparison==comparison {
                    DeskToneResultView(report:result)
                } else if let levels=recording.fixedLevels {
                    DeskToneOverview(levels:levels,reference:reference,comparison:comparison)
                }
            }
            .frame(maxWidth:.infinity,minHeight:288)
            Text(L("Nominal 2.5 GS/s · 01/23 pairing. Frequency, input assignment and voltage are unverified. The ratio uses ADC amplitudes. It includes the source, cable and probe."))
                .foregroundStyle(DeskColor.muted).font(.caption)
                .fixedSize(horizontal:false,vertical:true)
        }
        .padding(22).frame(width:746).background(DeskColor.panel)
        .foregroundStyle(DeskColor.ink).preferredColorScheme(.dark)
        .task(id:job) {await run()}
    }

    @MainActor private func run() async {
        guard let id=job else {return}
        let a=reference,b=comparison,source=recording
        let worker=Task.detached(priority:.userInitiated) {
            try DeskBufferTones.measure(source,reference:a,comparison:b) { count,_ in
                Task { @MainActor in
                    guard job==id else {return}
                    completed=max(completed,count)
                }
            }
        }
        let reply=await withTaskCancellationHandler {
            await worker.result
        } onCancel:{
            worker.cancel()
        }
        guard !Task.isCancelled,job==id,reference==a,comparison==b else {return}
        switch reply {
        case .success(let value):result=value
        case .failure:failed=true
        }
        job=nil
    }
}

/// The range preview uses slot statistics that were verified when the
/// recording opened. Changing the selection does not reread the file.
private struct DeskToneOverview:View {
    let levels:CenteredLevels
    let reference,comparison:Int

    private func row(_ slot:Int,_ input:Int,_ color:Color) -> some View {
        let lanes=levels.slots[slot].lanes.filter {$0.input==input}
        let low=lanes.map(\.minCode).min() ?? 0
        let high=lanes.map(\.maxCode).max() ?? 0
        let count=lanes.reduce(0) {$0+$1.atMinRail+$1.atMaxRail}
        return HStack(spacing:10) {
            Text(L("Segment {0}",slot+1)).frame(width:86,alignment:.leading)
            GeometryReader { bounds in
                let w=bounds.size.width/1024
                ZStack(alignment:.leading) {
                    Capsule().fill(DeskColor.line).frame(height:6)
                    Capsule().fill(color).frame(width:max(2,CGFloat(high-low+1)*w),height:8)
                        .offset(x:min(bounds.size.width-2,CGFloat(low+512)*w))
                    Rectangle().fill(DeskColor.ink.opacity(0.65)).frame(width:1,height:14)
                        .offset(x:512*w)
                }.frame(height:16)
            }.frame(height:16).accessibilityHidden(true)
            Text(verbatim:"\(low) … \(high)").font(mono(12)).frame(width:117,alignment:.trailing)
            Text(verbatim:count.formatted()).font(mono(12))
                .foregroundStyle(count>0 ? DeskColor.amber:DeskColor.muted)
                .frame(width:100,alignment:.trailing)
        }.frame(height:22)
    }

    private func channel(_ index:Int) -> some View {
        let name=levels.card+String(index),tint=DeskColor.trace(name)
        let ohms=levels.impedanceOhms?[index] ?? 1_000_000
        let bandwidth=levels.bandwidthMHz?[index] ?? levels.bandsMHz?[index] ?? levels.bandMHz
        return VStack(spacing:8) {
            HStack(alignment:.firstTextBaseline,spacing:12) {
                Text(verbatim:name).font(mono(16,.bold)).foregroundStyle(tint)
                Text(verbatim:(ohms==50 ? "50 Ω":"1 MΩ")+" · \(bandwidth) MHz").font(mono(12))
                Spacer()
                Text(L("Recorded ADC range")).font(.caption).foregroundStyle(DeskColor.muted)
                Text(L("Rail hits")).font(.caption).foregroundStyle(DeskColor.muted)
                    .frame(width:100,alignment:.trailing)
            }
            row(reference,index,tint.opacity(0.7))
            row(comparison,index,tint)
        }
        .padding(14).background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
    }

    var body:some View {
        VStack(alignment:.leading,spacing:10) {
            if levels.slots.indices.contains(reference),levels.slots.indices.contains(comparison) {
                channel(0)
                channel(1)
            }
            Text(L("Recorded limits span −512 to 511. The center mark is zero. Measure tones to fit every page."))
                .font(.caption).foregroundStyle(DeskColor.muted)
        }
    }
}

struct DeskToneResultView:View {
    let report:DeskBufferTones.Report

    private func note(_ issue:DeskBufferTones.Issue) -> String {
        switch issue {
        case .rail:return L("ADC limit reached")
        case .weak:return L("Signal too small")
        case .unresolved:return L("Too few cycles or near Nyquist")
        case .distortion:return L("Poor sine fit")
        case .frequencyDrift:return L("Frequency varies between pages")
        case .amplitudeDrift:return L("Amplitude varies between pages")
        }
    }

    private func row(_ record:Int,_ result:DeskBufferTones.Segment,_ scale:Double,_ tint:Color) -> some View {
        HStack(spacing:10) {
            Text(L("Segment {0}",record+1)).frame(width:88,alignment:.leading)
            if let issue=result.issue,let n=result.problemPage {
                Label(L("Page {0} · {1}",n,note(issue)),systemImage:"exclamationmark.triangle")
                    .foregroundStyle(DeskColor.amber)
                Spacer()
            } else {
                Text(verbatim:String(format:"%.4f MHz",result.frequency/1e6)).font(mono(12))
                    .frame(width:105,alignment:.trailing)
                GeometryReader { bounds in
                    let width=bounds.size.width*min(1,result.peak/512)
                    Capsule().fill(DeskColor.line).overlay(alignment:.leading) {
                        Capsule().fill(tint).frame(width:width)
                    }
                }.frame(height:7).accessibilityHidden(true)
                Text(verbatim:String(format:"%.2f",result.peak)).font(mono(12))
                    .frame(width:67,alignment:.trailing)
                Text(verbatim:String(format:"%.2f mVpp",result.peak*2*scale)).font(mono(12))
                    .frame(width:116,alignment:.trailing)
                Text(verbatim:String(format:"%.2f%%",100*result.worstResidual)).font(mono(12))
                    .frame(width:87,alignment:.trailing)
            }
        }
        .frame(height:22)
    }

    private func channel(_ value:DeskBufferTones.Channel)->some View {
        let name=report.card+String(value.index),tint=DeskColor.trace(name)
        let load=value.impedance==50 ? "50 Ω":"1 MΩ"
        return VStack(alignment:.leading,spacing:8) {
            HStack(alignment:.firstTextBaseline,spacing:12) {
                Text(verbatim:name).font(mono(16,.bold)).foregroundStyle(tint)
                Text(verbatim:load+" · "+String(value.bandMHz)+" MHz").font(mono(12))
                Spacer()
                Text(L("Amplitude change")).foregroundStyle(DeskColor.muted).font(.caption)
                if let db=value.changeDB {
                    Text(verbatim:String(format:"%+.3f dB",db)).font(mono(18,.bold))
                } else {Text(verbatim:"— dB").font(mono(15)).foregroundStyle(DeskColor.muted)}
            }
            HStack(spacing:10) {
                Text(L("Segment")).frame(width:88,alignment:.leading)
                Text(L("Frequency")).frame(width:105,alignment:.trailing)
                Spacer()
                Text(L("ADC peak")).frame(width:83,alignment:.trailing)
                Text(L("Estimated Vpp")).frame(width:116,alignment:.trailing)
                Text(L("Max residual")).frame(width:87,alignment:.trailing)
            }
            .font(.caption).foregroundStyle(DeskColor.muted)
            row(report.reference,value.reference,value.mVPerCode,tint.opacity(0.68))
            row(report.comparison,value.comparison,value.mVPerCode,tint)
        }
        .padding(14).background(DeskColor.well,in:RoundedRectangle(cornerRadius:9))
        .textSelection(.enabled)
    }

    var body:some View {
        VStack(spacing:10) {
            ForEach(report.channels,id:\.index) {channel($0)}
        }
    }
}
