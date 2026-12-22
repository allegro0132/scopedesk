import Foundation

/// A receipt is never an acquisition or a replacement for a page. Resolve
/// the entire report (including both front ends for a pair) before display.
struct DeskStartReport:Equatable {
    let levels:StreamStartLevels
    let paired:Bool
    let fromFile:Bool
    var filename:String {paired ? DuoNoStart.filename:levels.card+"-no-start.json"}
    var cards:String {paired ? "A + B":levels.card}
    var status:String {
        paired ? L("A + B · no start observed. Both cards stopped. No waveform DMA.")
            : L("Card {0} · no start observed. The card stopped. No waveform DMA.",levels.card)
    }
    static func accepts(_ name:String)->Bool {
        [DuoNoStart.filename,"A-no-start.json","B-no-start.json"].contains(name)
    }
    static func read(_ url:URL)throws -> Self {
        guard accepts(url.lastPathComponent) else {throw SD200Recording.invalid}
        let levels=try StreamStartLevels.read(url)
        let value=Self(levels:levels,paired:url.lastPathComponent==DuoNoStart.filename,fromFile:true)
        guard levels.expired,levels.frameSHA256==nil,value.filename==url.lastPathComponent else {
            throw SD200Recording.invalid
        }
        return value
    }
}

/// Kept outside DeskModel observation so that validation of thousands
/// of frames cannot enqueue thousands of main-thread view updates.
final class DeskRecordingOpen:@unchecked Sendable {
    struct Snapshot:Sendable,Equatable {
        var stage:SD200ReadStage = .header
        var checking:String?
        var fileNumber:Int?
        var cancelled=false
        var count:(done:Int,total:Int)? {
            switch stage {
            case .pages(_,let n,let total),.frames(_,let n,let total),.conversion(_,let n,let total):
                return total>0 && (0...total).contains(n) ? (n,total):nil
            default:return nil
            }
        }
    }

    let name:String
    let files:Int
    let began=ProcessInfo.processInfo.systemUptime
    private let lock=NSLock()
    private var value=Snapshot()
    var snapshot:Snapshot {lock.withLock {value}}

    init(_ url:URL,files:Int=1) {
        name=url.lastPathComponent
        self.files=files
    }

    func requestStop() {lock.withLock {value.cancelled=true}}
    func checking(_ url:URL,number:Int) throws {
        try lock.withLock {
            guard !value.cancelled else {throw CancellationError()}
            value.checking=url.lastPathComponent
            value.fileNumber=number
            value.stage = .header
        }
    }
    var observer:SD200ReadStage.Observer {
        { [self] stage in
            try lock.withLock {
                guard !value.cancelled else {throw CancellationError()}
                value.stage=stage
            }
        }
    }
}

/// ScopeDesk's readout for an SD200 time trace. A gate can contain
/// isolated transitions, one test step or many random crossings. Preserve
/// the actual crossing metrics for inspection and never filter the samples.
enum DeskPeriodNotice:Equatable {
    case fewCycles, scattered

    static func warning(_ metrics:TraceMetrics?,timed:Bool) -> Self? {
        guard timed,let metrics,metrics.frequencyHz != nil,
              let mean=metrics.periodS,mean.isFinite,mean>0 else {return nil}
        // ScopeDSP measures like-polarity crossings, preferring rising
        // when it has two. Three periods require four such edges.
        let edges=metrics.risingEdges>1 ? metrics.risingEdges:metrics.fallingEdges
        guard edges>=4,let jitter=metrics.jitterRmsS else {return .fewCycles}
        return jitter.isFinite && jitter<=mean*0.2 ? nil:.scattered
    }

    var title:String {
        switch self {
        case .fewCycles:return L("Under 3 cycles")
        case .scattered:return L("Unstable period")
        }
    }

    var reason:String {
        switch self {
        case .fewCycles:return L("Fewer than three complete cycles in this selection. Widen the measurement range to check for repetition.")
        case .scattered:return L("RMS period variation exceeds 20% of the mean. Noise or modulation can produce irregular crossings.")
        }
    }
}

/// A compact view of the stream budgets produced while verifying the file.
/// The two cards have separate time origins. Each calculation stays on its
/// own clock, even when the start pulse was shared.
struct DeskStreamTiming:Equatable {
    struct Row:Equatable,Identifiable {
        let value:RingBudget
        let slots:Int
        let receiveUS:Int?
        let received:Int?
        let controllerUS:Int
        let setupUS,releaseUS:Int?
        let cadence:DeskReadCadence?
        init(_ file:RingFile) {
            cadence=DeskReadCadence(file.report.layout,reads:file.report.frames)
            value=file.budget
            slots=file.report.layout.slots
            let s=file.report.stats
            received=file.report.hostBytesPerSecond
            receiveUS=received != nil ? s.lastReceiveUS-s.firstReceiveUS:nil
            // The validated control receipt includes ARM and STOP, even when
            // the host retained only one logical block. It excludes saving.
            controllerUS=Int(file.report.control[3])
            setupUS=file.report.front?.fields["RingFrontSetupUS"]
            releaseUS=file.report.front?.fields["RingFrontReleaseUS"]
        }
        // Board cursor lead is separate from pending host acknowledgements.
        var stages:[Int] {
            [value.beforeCursor.totalUS,value.cursorRead.totalUS+value.afterCursor.totalUS,nonMaster,master]
        }
        var intervalUS:Int? {retained==nil ? nil:span}
        var nominalBlockUS:Double {Double(value.nominalBlockNS)/1000}
        var id:String {value.card}
        var retained:Int? {value.payloadBytesPerSecond}
        var nominal:Int {value.nominalBytesPerSecond}
        var span:Int {value.lastEndUS-value.firstEndUS}
        // Master is nested inside fetch. It must not be added again.
        var preRead:Int {value.beforeCursor.totalUS+value.cursorRead.totalUS+value.afterCursor.totalUS}
        var cursorToEndUS:Int {value.cursorRead.totalUS+value.afterCursor.totalUS+read}
        var read:Int {value.fetch.totalUS}
        var nonMaster:Int {read-value.master.totalUS}
        var master:Int {value.master.totalUS}
        var total:Int {preRead+read}
        var driverRate:Int? {
            guard controllerUS>=total,controllerUS>0 else {return nil}
            let (bytes,overflow)=value.retainedBytes.multipliedReportingOverflow(by:1_000_000)
            return overflow ? nil:bytes/controllerUS
        }
    }
    let rows:[Row]
    var simulation:Bool {rows.contains{$0.value.origin != "directDMA"}}
    var maximum:Int {rows.reduce(1) { max($0,$1.nominal,$1.retained ?? 0,$1.received ?? 0,$1.driverRate ?? 0) }}
    init?(_ item:SD200Recording) {
        switch item {
        case .stream(let file,_,_,_):rows=[Row(file)]
        case .duo(let pair,_,_,_,_):rows=[Row(pair.a),Row(pair.b)]
        default:return nil
        }
        guard rows.allSatisfy({ $0.nonMaster>=0 && $0.preRead>=0 && $0.master>=0 &&
                                $0.total==$0.value.lastEndUS && $0.total>0 && $0.nominal>0 }) else {return nil}
    }
}

/// A view of one already opened record. Deliberately has no paths to
/// discovery, capture, the live calibration table or any driver method.
struct DeskRecordDisplay:Equatable {
    enum Mode:CaseIterable {
        case raw,inputs,millivolts
        var title:String {
            switch self {
            case .raw:return L("Raw ADC")
            case .inputs:return L("Input pairs")
            case .millivolts:return L("Estimated mV")
            }
        }
    }

    let pageID:UUID
    let section:String
    let sections:[String]
    let number,total,reference:Int
    let streaming,fullPairs,streamPairs,scale,clock:Bool
    let timing:DeskStreamTiming?
    let mode:Mode?

    let segmentCard:String?

    func label(_ name:String) -> String {
        guard let card=segmentCard,let index=sections.firstIndex(of:name) else {return name}
        return L("{0} · Segment {1}",card,index+1)
    }

    /// Keep section identifiers stable for file navigation and reports.
    /// In the window, distinguish segment A1 from physical input A1.
    func sourceLabel(_ original:String) -> String {
        guard segmentCard != nil else {return original}
        var parts=original.components(separatedBy:" · ")
        guard parts.count>1,parts[1]==section else {return original}
        parts[1]=label(section)
        return parts.joined(separator:" · ")
    }

    var paired:Bool {fullPairs || streamPairs}
    var modes:[Mode] {
        guard paired else {return [.raw]}
        return scale ? [.raw,.inputs,.millivolts]:[.raw,.inputs]
    }
    var show:Bool {paired || total>1 || sections.count>1 || timing != nil}

    init(_ item:SD200Recording,id:UUID,page:Int,grouped:Bool,estimated:Bool,nominal:Bool,
         refined:Bool,mean:Int) {
        pageID=id
        section=item.section
        sections=item.sections
        switch item {
        case .joint: segmentCard="A+B"
        case .fast,.passive,.manual,.input,.edge,.burst,.returnStep:
            segmentCard=String(item.section.prefix(1))
        case .long,.short,.stream,.duo: segmentCard=nil
        }
        streaming=item.streamFile != nil
        timing=DeskStreamTiming(item)
        fullPairs=item.supportsPairs
        streamPairs=item.supportsStreamPairs
        scale=item.hasScale
        clock=item.supportsNominalClock
        number=page
        total=item.pages
        reference=item.focus
        if mean>0 || refined {
            mode=nil
        } else if grouped && nominal==clock {
            mode=estimated ? .millivolts:.inputs
        } else if !grouped && !estimated && !nominal {
            mode = .raw
        } else {mode=nil}
    }
}

@MainActor
extension DeskModel {
    var recordingDisplay:DeskRecordDisplay? {
        guard let item=replayedSD200,!sdStepView,!running,sdStartReport==nil else {return nil}
        let display=DeskRecordDisplay(item,id:page.id,page:sdPage,grouped:sdPreviewPairs || sdStreamPairs,
                      estimated:sdEstimatedMV,nominal:sdNominalClock,refined:sdTDCOrigin,mean:sdStreamMean)
        return display.show ? display:nil
    }

    var bufferReferenceIndex:Int? {
        guard match==nil,viewport.bounds==0..<frame.count else {return nil}
        return replayedSD200?.bufferReference(in:frame,page:sdPage)
    }

    var bufferSpan:FullRateSpan? {
        guard let i=bufferReferenceIndex else {return nil}
        return FullRateSpan.allCases.first { $0.window(reference:i,count:frame.count)==viewport.range }
    }

    /// Zoom the current page without decoding or resampling it.
    func showBufferWindow(_ range:Range<Int>) {
        guard range.lowerBound>=0,range.upperBound<=frame.count,!range.isEmpty,
              viewport.bounds==0..<frame.count else {return}
        viewport.set(first:range.lowerBound,count:range.count)
        if !range.contains(a) || !range.contains(b) {placeCursors()}
    }

    func resetBufferWindow(from view:DeskRecordDisplay) {
        guard !locked,plot == .time,match==nil,recordingDisplay==view,view.fullPairs else {return}
        viewport=ScopeViewport(recordRange)
        placeCursors()
    }

    func focusBuffer(_ span:FullRateSpan,from view:DeskRecordDisplay) {
        guard !locked,plot == .time,match==nil,recordingDisplay==view,
              view.fullPairs,view.clock,view.reference>0 else {return}
        if let i=bufferReferenceIndex,let range=span.window(reference:i,count:frame.count) {
            showBufferWindow(range)
        } else {
            openSD200(page:view.reference,previewPairs:true,nominalClock:true,
                      estimateMV:sdEstimatedMV,tdcOrigin:sdTDCOrigin,bufferZoom:span)
        }
    }

    /// Quick views replace the page layout in a single decode. Clearing
    /// rolling means and fine time together avoids mixed time coordinates.
    func displayRecord(_ view:DeskRecordDisplay,_ mode:DeskRecordDisplay.Mode) {
        guard !locked,recordingDisplay==view,view.modes.contains(mode),view.mode != mode else {return}
        let paired=mode != .raw
        openSD200(page:view.number,previewPairs:paired && view.fullPairs,
                  nominalClock:paired && view.clock,estimateMV:mode == .millivolts,
                  tdcOrigin:false,streamMean:0,streamPairs:paired && view.streamPairs,
                  bufferZoom:paired && view.fullPairs ? bufferSpan:nil)
    }

    func selectJointGroup(_ group:Int,from view:DeskRecordDisplay) {
        guard !locked,recordingDisplay==view,let history=sdJointHistory,
              let current=history.current(sdRecording),current != group,
              history.entries.contains(where:{$0.id==group}) else {return}
        openSD200(jointGroup:group)
    }

    func selectRecord(_ name:String,from view:DeskRecordDisplay) {
        guard !locked,recordingDisplay==view,view.sections.contains(name),view.section != name else {return}
        openSD200(section:name)
    }

    func seekRecord(page n:Int,from view:DeskRecordDisplay) {
        guard !locked,recordingDisplay==view,(1...view.total).contains(n),n != view.number else {return}
        openSD200(page:n)
    }
}
