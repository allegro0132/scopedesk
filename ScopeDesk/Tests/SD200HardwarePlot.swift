import AppKit
import SwiftUI

/// Offline. Exercise the same model, cursor handling, and Canvas as the
/// signed host. The only inputs are local, immutable recording files.
@main @MainActor struct SD200HardwarePlot {
    static func main() async throws {
        let args=CommandLine.arguments
        precondition(args.count>=3)
        if ["--stream","--stream-zh"].contains(args[1]) {
            ScopeStrings.shared.language=args[1]=="--stream-zh" ? .simplifiedChinese:.english
            try streamPlot(args)
            return
        }
        let directory=args[1]=="-" ? nil:URL(fileURLWithPath:args[1],isDirectory:true)
        for layout in [ScopeFrame.jointLanes,ScopeFrame.jointPairs,ScopeFrame.laneNames,ScopeFrame.pairNames] {
            let colors=layout.map(DeskColor.trace)
            precondition(Set(colors).count==colors.count && !colors.contains(DeskColor.accent))
        }
        var checked=0, streams=0
        for (i,path) in args.dropFirst(2).enumerated() {
            let desk=DeskModel()
            func ready() async throws {
                for _ in 0..<9000 {
                    if !desk.busy {
                        if let message=desk.error {throw ScopeError(message)}
                        return
                    }
                    try await Task.sleep(nanoseconds:10_000_000)
                }
                throw ScopeError("SD200 plot timed out")
            }
            func draw(_ name:String) throws -> Data {
                let canvas=TimePlot(desk:desk)
                    .frame(width:960,height:460).background(DeskColor.well)
                    .environment(\.colorScheme,.dark)
                let renderer=ImageRenderer(content:canvas)
                renderer.scale=1
                guard let cg=renderer.cgImage,cg.width==960,cg.height==460,
                      let png=NSBitmapImageRep(cgImage:cg).representation(using:.png,properties:[:]),
                      png.count>6000 else {throw ScopeError("Empty SD200 plot")}
                if let directory {
                    try png.write(to:directory.appendingPathComponent(String(i)+"-"+name+".png"),
                                  options:.withoutOverwriting)
                }
                return png
            }

            precondition(desk.sdHardwareGuide==nil)
            desk.openSD200(URL(fileURLWithPath:path))
            try await ready()
            guard let item=desk.sdRecording else {throw SD200Recording.invalid}
            if item.streamFile != nil {
                precondition(!desk.sdStreamPairs && !desk.sdPreviewPairs && desk.sdStreamMean==0)
                precondition(desk.frame.channels==ScopeFrame.laneNames && desk.sdHardwareGuide==nil)
                if !item.supportsStreamPairs {
                    precondition(!item.supportsStreamMean)
                    print("Stream plot kept raw",path)
                    continue
                }
                for section in item.sections {
                    desk.openSD200(section:section,page:1,nominalClock:false,estimateMV:false,streamMean:0)
                    try await ready()
                    guard let current=desk.sdRecording,let file=current.streamFile else {throw SD200Recording.invalid}
                    let report=file.report
                    let original=desk.frame
                    let raw=try draw(section+"-raw")
                    desk.openSD200(streamPairs:true)
                    try await ready()
                    let names=ScopeFrame.streamPairLabels(report.divisor)
                    precondition(desk.sdStreamPairs && desk.sdStreamMean==0 && desk.frame.channels==names)
                    precondition(Set(names.map(DeskColor.trace)).count==2 && desk.frame.count==original.count*2)
                    precondition(!desk.sdEstimatedMV && !desk.sdNominalClock && desk.sdHardwareGuide==nil)
                    let paired=try draw(section+"-pairs")
                    precondition(paired != raw)
                    for n in 0...1 {
                        let samples=desk.frame.values[names[n]]!
                        for j in 0...1 {
                            let expected=original.values["L"+String(n+j*2)]!
                            precondition(stride(from:j,to:samples.count,by:2).map{samples[$0]}==expected)
                        }
                    }
                    desk.openSD200(page:current.pages,nominalClock:true,estimateMV:current.hasScale)
                    try await ready()
                    precondition(desk.sdPage==current.pages && desk.sdNominalClock && desk.sdStreamPairs)
                    precondition(desk.sdEstimatedMV==current.hasScale && desk.frame.intervalS==Double(report.divisor)/2.5e9)
                    precondition(desk.frame.first+desk.frame.count==2*report.groups)
                    _=try draw(section+"-tail")
                    desk.openSD200(page:1,streamMean:2)
                    try await ready()
                    precondition(desk.sdStreamMean==2 && !desk.sdStreamPairs && desk.sdNominalClock)
                    desk.openSD200(streamPairs:true)
                    try await ready()
                    precondition(desk.sdStreamMean==0 && desk.sdStreamPairs && desk.sdNominalClock)
                    desk.openSD200(streamMean:0)
                    try await ready()
                    precondition(desk.sdStreamMean==0 && !desk.sdStreamPairs && desk.frame.channels==ScopeFrame.laneNames)
                    streams+=1
                }
                print("Stream plot",path,item.sections.count,"members")
                continue
            }
            let sections=item.sections
            for (j,section) in sections.enumerated() {
                if j>0 {
                    desk.openSD200(section:section,previewPairs:false,estimateMV:false)
                    try await ready()
                }
                guard let selected=desk.sdRecording else {throw SD200Recording.invalid}
                guard let reading=selected.analogReading else {
                    precondition(desk.sdHardwareGuide==nil)
                    continue
                }
                guard let raw=desk.sdHardwareGuide else {throw ScopeError("Missing trigger marker for "+section)}
                let n=reading.point
                let group=Double(n.groupNumerator)/Double(n.groupDenominator)
                let ref=Int(desk.frame.metadata.details["referenceIndex"]!)!
                precondition(abs(raw.edge-Double(ref)-group)<1e-8 && raw.fraction(in:0..<desk.frame.count) != nil)
                precondition(raw.fraction(in:0..<ref)==nil && raw.fraction(in:0..<1)==nil)
                if case .joint=selected {precondition(raw.input.first=="A")}
                let band=raw.band
                precondition((band != nil)==selected.hasScale)
                if let band {
                    precondition(band.channels.count==2 && (band.active>band.rearm)==raw.rising)
                    precondition(band.unit=="code")
                }

                if selected.supportsPairs {
                    desk.openSD200(page:1)
                    try await ready()
                    precondition(desk.sdHardwareGuide?.fraction(in:0..<desk.frame.count)==nil)
                    desk.openSD200(previewPairs:true,nominalClock:true,estimateMV:selected.hasScale,
                                   tdcOrigin:selected.supportsTDCOrigin,focusEdge:true)
                    try await ready()
                    guard let pair=desk.sdHardwareGuide,let estimate=reading.pairEstimate,
                          let fraction=pair.fraction(in:desk.viewport.range) else {throw SD200Recording.invalid}
                    precondition(abs(pair.edge-Double(desk.a)-Double(estimate.numerator)/Double(estimate.denominator))<1e-8)
                    precondition(desk.sdPage==selected.focus && fraction>=0.49 && fraction<=0.51)
                    if let band {
                        let scale:CenteredLevels.Scale
                        if case .joint(let f,_)=selected {
                            let c=f.pairedLevels![0]
                            scale=c.scales[c.comparator!.input]
                        } else {
                            let c=selected.fixedLevels!
                            scale=c.scales[c.comparator!.input]
                        }
                        guard let value=pair.band else {throw SD200Recording.invalid}
                        precondition(value.channels.count==1 && value.unit==ScopeFrame.estimatedMV)
                        precondition(abs(band.active*scale.mvPerCode+scale.zeroMV-value.active)<1e-8)
                        precondition(abs(band.rearm*scale.mvPerCode+scale.zeroMV-value.rearm)<1e-8)
                        precondition(value.active==band.activeMV && value.rearm==band.rearmMV)
                    }
                }
                if j==0 || desk.frame.metadata.format==AnalogCapture.marker {
                    let suffix=j==0 ? "" : "-"+String(j+1)
                    let old=desk.frame
                    desk.sdShowHardwareTrigger=false
                    let off=try draw("off"+suffix)
                    desk.sdShowHardwareTrigger=true
                    let on=try draw("on"+suffix)
                    precondition(on != off && desk.frame.values==old.values && desk.frame.metadata==old.metadata)
                }
                if case .edge(let file,let slot)=selected {
                    precondition(!desk.sdStepView && desk.frame.metadata.format==AnalogCapture.marker)
                    let marks=selected.stepMarks(in:desk.frame)
                    let step=file.steps[slot]
                    precondition(marks.count>=2 && marks.filter({$0.kind == .threshold}).count==step.lanes.compactMap({$0.levelGroups}).count)
                    for mark in marks {
                        precondition(mark.column%2==file.capture.input && mark.channel==ScopeFrame.laneNames[mark.column])
                        precondition(abs(mark.index-raw.edge-mark.relativeGroups)<1e-8)
                    }
                }
                let checkedDigest=desk.frame.metadata.details["sha256"]!
                if let step=selected.internalStep {
                    precondition(selected.stepMarks(in:desk.frame).isEmpty)
                    desk.openSD200(stepView:true)
                    try await ready()
                    let span=FullEdgeReadout.stepWindow
                    func checkStep(_ width:Int) throws {
                        let w=desk.frame
                        precondition(desk.sdStepView && w.first==width*span.lowerBound && w.count==width*span.count)
                        precondition(w.metadata.details["page"]==nil && w.metadata.details["windowGroups"]==String(span.count))
                        precondition(w.metadata.details["sha256"]==checkedDigest)
                        precondition(desk.viewport.range==0..<w.count && !desk.sdEstimatedMV)
                        let list=selected.stepMarks(in:w)
                        let ref=Int(w.metadata.details["referenceIndex"]!)!
                        precondition(ref==width*240000 && desk.sdHardwareGuide?.fraction(in:desk.viewport.range) != nil)
                        for mark in list {
                            let lane=step.lanes.first { $0.column==mark.column }!
                            let p:Double
                            switch mark.kind {
                            case .start:p=lane.startGroups!
                            case .finish:p=lane.finishGroups!
                            case .half:p=lane.halfGroups!
                            case .threshold:p=lane.levelGroups!
                            }
                            let x=Double(ref)+p*Double(width)+Double(width>1 ? mark.column%2:0)
                            precondition(abs(mark.index-x)<1e-8 && abs(mark.relativeGroups-(p-group))<1e-8)
                            precondition(mark.channel==w.channels[mark.column/width])
                            if case .joint=selected {precondition(mark.channel.first=="A")}
                        }
                        for page in [selected.focus-1,selected.focus,selected.focus+1] {
                            let raw=try selected.frame(page:page,previewPairs:width==2)
                            let intersection=max(raw.first,w.first)..<min(raw.first+raw.count,w.first+w.count)
                            precondition(intersection.count==raw.count)
                            for c in w.channels {
                                let lo=intersection.lowerBound-w.first
                                precondition(w.values[c]![lo..<(lo+raw.count)].elementsEqual(raw.values[c]!))
                            }
                        }
                        let permitted=step.lanes.reduce(0) { count,lane in
                            count+[lane.startGroups,lane.finishGroups,lane.levelGroups,lane.halfGroups].compactMap { $0 }.filter { abs($0)<239999 }.count
                        }
                        precondition(list.count>=permitted)
                    }
                    try checkStep(2)
                    if j==0 { _=try draw("step-pairs") }
                    desk.openSD200(page:selected.focus,previewPairs:false)
                    try await ready()
                    try checkStep(1)
                    if j==0 { _=try draw("step-raw") }
                    desk.openSD200(focusEdge:true)
                    try await ready()
                    precondition(!desk.sdStepView && desk.sdPage==selected.focus && desk.viewport.range.count==128)
                    precondition(selected.stepMarks(in:desk.frame).isEmpty)
                } else {
                    do {
                        _=try selected.frame(page:selected.focus,stepView:true)
                        throw ScopeError("Unexpected internal step on "+path)
                    } catch {
                        precondition(error.scopeDescription==SD200Recording.invalid.scopeDescription)
                    }
                }
                checked+=1
            }
            print("Trigger plot",URL(fileURLWithPath:path).lastPathComponent,sections.count,"sections")
        }
        precondition(checked>0 || streams>0)
        if streams>0 {print("SD200 stream pairs:",streams,"members, raw, paired, mean and page navigation")}
        print("SD200 plots:",checked,"analog records, simulated and/or saved files only")
    }
}
