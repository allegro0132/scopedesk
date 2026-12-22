import Foundation

/// Expected voltages at a 5160 jack. This is a display calculation for the
/// zero-offset front-end draft. It does not imply input or overload limits.
struct DeskSignalExtent:Equatable {
    let lowUV,highUV:Int
    var peakUV:Int {max(abs(lowUV),abs(highUV))}

    /// The edge-level parser has a smaller bound. Keep its limit intact.
    /// Here even values outside the widest display must be visible as such.
    static func read(_ text:String) -> Int? {
        guard text.utf8.count<=40 else {return nil}
        let string=text.trimmingCharacters(in:.whitespaces)
        let negative=string.first=="-" || string.first=="−"
        let number=string.dropFirst(negative || string.first=="+" ? 1:0)
        let digits=number.split(separator:".",omittingEmptySubsequences:false)
        guard (1...2).contains(digits.count),digits[0].utf8.count<=5,
              digits.count==1 ? !digits[0].isEmpty:(1...3).contains(digits[1].utf8.count),
              digits.allSatisfy({ $0.utf8.allSatisfy { (48...57).contains($0) } }) else {return nil}
        let part=digits.count==2 ? String(digits[1]):""
        guard let value=Int(String(digits[0])+part+String(repeating:"0",count:3-part.count)) else {return nil}
        return negative ? -value:value
    }

    init?(_ low:String,_ high:String) {
        guard let a=Self.read(low),let b=Self.read(high),a<=b else {return nil}
        lowUV=a
        highUV=b
    }
}

struct DeskRangeEntry:Equatable {
    var low="",high=""
    var empty:Bool {low.isEmpty && high.isEmpty}
    var extent:DeskSignalExtent? {DeskSignalExtent(low,high)}
}

/// Reserve the same fraction of each half of the nominal Vpp display.
/// One linked pair uses the envelope of both entries, never the larger
/// peak-to-peak difference alone. All boundary decisions use integers.
struct DeskRangePlan:Equatable {
    enum Reserve:Int,CaseIterable {case none=0,ten=10,twenty=20}
    var primary=DeskRangeEntry()
    var other=DeskRangeEntry()
    var reserve:Reserve = .ten

    struct Fit:Equatable {
        let first:DeskSignalExtent
        let second:DeskSignalExtent?
        let reserve:Reserve

        var peakUV:Int {max(first.peakUV,second?.peakUV ?? 0)}
        func marginUV(_ spanMV:Int) -> Int {spanMV*500-peakUV}
        func allows(_ spanMV:Int) -> Bool {
            TomicProfile.testRanges.contains(spanMV) && peakUV*100<=spanMV*500*(100-reserve.rawValue)
        }
        var smallest:Int? {TomicProfile.testRanges.first(where:allows)}
    }

    func fit(linked:Bool) -> Fit? {
        guard let a=primary.extent else {return nil}
        let b=other.extent
        guard other.empty || (linked && b != nil) else {return nil}
        return Fit(first:a,second:b,reserve:reserve)
    }
}

/// Capture the exact channel and connection displayed when the sheet opened.
/// An earlier estimate cannot write through a different front-end selection.
struct DeskRangeSelection:Identifiable {
    let id=UUID()
    let observed:DeskObservation
    let row:DeskFrontRow
    let input:Int
    var linked:Bool {!row.preset.separate}
    var currentMV:Int {row.range(input)}
    var name:String {row.id+String(input)}
    var other:String {row.id+String(1-input)}
}

@MainActor
extension DeskModel {
    var rangeSelection:DeskRangeSelection? {
        guard !devices.trigger,(0...1).contains(devices.input),
              let row=frontRows.first(where:{$0.id==devices.selectedCard && !$0.verified})
        else {return nil}
        return DeskRangeSelection(observed:devices.observation,row:row,input:devices.input)
    }

    func matchesRangeSelection(_ s:DeskRangeSelection) -> Bool {
        guard let next=rangeSelection else {return false}
        return s.observed==next.observed && s.row==next.row && s.input==next.input
    }

    @discardableResult
    func useRange(_ spanMV:Int,for plan:DeskRangePlan,selection s:DeskRangeSelection) -> Bool {
        guard !locked,!waitingForDevice,!devices.scanning,!devices.rechecking,
              matchesRangeSelection(s),spanMV != s.currentMV,
              plan.fit(linked:s.linked)?.allows(spanMV)==true,
              s.row.applying(.range(spanMV),input:s.input) != nil else {return false}
        editFront(s.row,input:s.input,.range(spanMV))
        return frontRows.first(where:{$0.id==s.row.id})?.range(s.input)==spanMV
    }
}
