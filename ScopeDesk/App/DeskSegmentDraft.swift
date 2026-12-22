import Foundation

/// One volatile request shared by the segment diagram and inspector.
/// Only SD200Plan can turn this draft into an action.
struct DeskSegmentDraft:Equatable {
    enum Renewal { case stop,quiet,completed }
    var depth:InputDepth = .two
    var origin:InputOrigin = .standard
    var renewal:Renewal = .stop
    var deadline:InputDeadline = .standard
    var holdoff:InputHoldoff = .off

    static func depths(_ version:Int, joint:Bool) -> [InputDepth] {
        if joint {
            return version>=201 ? InputDepth.allCases.filter { $0.permitsSharedInput(version:version) }:[.two]
        }
        return version>=155 ? InputDepth.allCases.filter { $0.minimumVersion<=version }:[.two]
    }

    func waitLimit(_ version:Int,joint:Bool) -> InputDeadline {
        if joint { return InputDeadline.long.sharedAvailable(version) ? deadline:.standard }
        return renewal == .stop && InputDeadline.long.available(version) ? deadline:.standard
    }

    mutating func select(_ count:InputDepth, version:Int, joint:Bool) {
        guard Self.depths(version,joint:joint).contains(count) else {return}
        if joint || !count.canRenew(version) || (renewal == .completed && !count.canRepeatCompleted(version)) {
            renewal = .stop
        }
        if !holdoff.fits(count,deadline:waitLimit(version,joint:joint),version:version) { holdoff = .off }
        depth=count
    }

    mutating func discardWait() {
        renewal = .stop
        deadline = .standard
        holdoff = .off
    }
}

/// One trigger creates one slot per card. A group comprises four ADC
/// codes. Dead time and waiting for edges are not stored samples.
struct DeskSegmentBudget:Equatable {
    let count:Int
    let cards:Int
    let before,after:Int
    let pages:Int
    let bytes:Int
    var requiredSpace:Int { bytes + 8*1024*1024 }
    var groups:Int { before+after }
    var codes:Int { groups*4*count*cards }
    var ms:Double { Double(groups)/1_250_000 }
    var reference:Double { Double(before)/Double(groups) }

    static func nearest(_ x:Double,width:Double) -> InputOrigin? {
        guard x.isFinite,width.isFinite,width>0 else {return nil}
        let fraction=max(0,min(1,x/width))
        func distance(_ point:InputOrigin) -> Double {
            abs(Double(point.before)/Double(point.before+point.after)-fraction)
        }
        return InputOrigin.allCases.min {distance($0)<distance($1)}
    }

    init?(_ draft:DeskSegmentDraft, version:Int,joint:Bool) {
        guard DeskSegmentDraft.depths(version,joint:joint).contains(draft.depth),
              draft.origin == .standard || version >= (joint ? 165:158) else { return nil }
        count=draft.depth.rawValue
        cards=joint ? 2:1
        before=draft.origin.before
        after=draft.origin.after
        pages=draft.depth.pages*cards
        if joint {
            bytes=PairedAnalogFile.headerSize+count*PairedAnalogFile.cardSize
        } else {
            bytes=InputFile.headerSize+pages*FullAnalogAudit.size
        }
    }
}
