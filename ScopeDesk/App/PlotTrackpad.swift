import SwiftUI

/// AppKit delivers signed changes, not an absolute scale. Keep the
/// original anchor across decimation changes and integrate in log space:
/// a closing pinch can never cross zero and rebound. End is not a sample.
struct TrackpadTimePinch {
    private var motion:TimeZoomMotion?
    private var logScale=0.0
    private var direction=0
    var active:Bool {motion != nil}

    mutating func update(_ current:ScopeViewport,delta:Double,began:Bool,ended:Bool,
                         origin:()->TimeZoomMotion)->ScopeViewport? {
        if ended {self=Self();return nil}
        guard delta.isFinite else {return nil}
        if began || motion==nil || motion?.origin.bounds != current.bounds {
            self=Self()
            motion=origin()
        }
        guard let motion,delta != 0 else {return nil}
        // Finger lift can produce a small opposite movement before ended.
        // Commit the direction only after the initial contact jitter.
        if direction==0 {
            logScale+=delta
            guard abs(logScale)>=0.005 else {return nil}
            direction=logScale<0 ? -1:1
        } else {
            guard delta*Double(direction)>0 else {return nil}
            logScale+=delta
        }
        let start=motion.origin
        logScale=min(log(Double(start.range.count)),max(-log(start.zoom),logScale))
        let target=motion.view(exp(logScale))
        // Reciprocal gestures may round to one sample short of full view.
        let next=direction<0 && target.travel<=1 ? ScopeViewport(target.bounds):target
        guard direction<0 ? next.range.count>current.range.count:next.range.count<current.range.count else {return nil}
        return next
    }
}

/// Observe only the plot under the pointer. SwiftUI still owns clicks and drags.
struct PlotTrackpad: NSViewRepresentable {
    var desk: DeskModel?=nil
    var history:((NSEvent,CGPoint,CGSize)->Bool)?=nil

    func makeNSView(context: Context) -> Receiver { Receiver() }
    func updateNSView(_ view: Receiver, context: Context) { view.desk = desk;view.history=history }
    static func dismantleNSView(_ view: Receiver, coordinator: ()) { view.detach() }

    final class Receiver: NSView {
        weak var desk: DeskModel?
        var history:((NSEvent,CGPoint,CGSize)->Bool)?
        private var monitor: Any?
        private var pan = ScopePan()
        private var pinch = TrackpadTimePinch()
        private var lastPinchTime:TimeInterval=0
        private var scrolling: DeskPlot?
        private var zoomChannel: String?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe, .smartMagnify, .magnify, .keyDown]) {
                [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            pinch = TrackpadTimePinch()
            scrolling = nil
            zoomChannel = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let window, event.window === window, window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
            if let history {
                guard modifiers.isEmpty,event.type != .keyDown,event.type != .swipe else {return false}
                let point=convert(event.locationInWindow,from:nil)
                guard visibleRect.contains(point),bounds.width>0,bounds.height>0 else {return false}
                return history(event,CGPoint(x:point.x,y:isFlipped ? point.y:bounds.height-point.y),bounds.size)
            }
            guard let desk else {return false}
            if pinch.active && (event.timestamp-lastPinchTime>0.5 || desk.plot != .time) {
                pinch=TrackpadTimePinch()
            }
            if event.type == .magnify {
                guard desk.plot == .time else {return false}
                let point=convert(event.locationInWindow,from:nil)
                let ended=event.phase.contains(.ended) || event.phase.contains(.cancelled)
                guard pinch.active || (modifiers.isEmpty && visibleRect.contains(point)) else {return false}
                scrolling=nil
                zoomChannel=nil
                let grid=PlotGeometry(bounds.size)
                lastPinchTime=event.timestamp
                let next=pinch.update(desk.horizontalView,delta:event.magnification,
                                      began:event.phase.contains(.began),ended:ended) {
                    desk.timeZoomMotion(anchor:grid.fraction(point))
                }
                if let next {desk.moveHorizontal(next,panning:false)}
                return true
            }
            if pinch.active && (event.type == .scrollWheel || event.type == .smartMagnify) {return true}
            if event.type == .keyDown {
                guard modifiers == .option, !(window.firstResponder is NSTextView),
                      event.keyCode == 123 || event.keyCode == 124 else { return false }
                if !event.isARepeat { desk.stepPlot(forward: event.keyCode == 124) }
                return true
            }
            let point = convert(event.locationInWindow, from: nil)
            guard modifiers.isEmpty, visibleRect.contains(point) else { return false }
            if event.type == .swipe {
                guard abs(event.deltaX) > abs(event.deltaY) else { return false }
                scrolling = nil
                desk.stepPlot(forward: event.deltaX > 0)
                return true
            }
            guard desk.plot == .time || desk.plot == .logic else { return false }
            let grid = PlotGeometry(bounds.size)
            let original = desk.plot == .logic ? desk.busView : desk.horizontalView
            var view = original
            if event.type == .smartMagnify {
                scrolling = nil
                if desk.plot == .time,view.travel==0,desk.armed {
                    desk.zoomTime(2,anchor:grid.fraction(point))
                    return true
                }
                if view.travel == 0 { view.magnify(2, anchor: grid.fraction(point)) }
                else { view = ScopeViewport(view.bounds) }
            } else {
                guard event.hasPreciseScrollingDeltas else { return false }
                if event.phase.contains(.began) || (event.phase.isEmpty && event.momentumPhase.isEmpty) {
                    scrolling = nil
                    zoomChannel = nil
                }
                let dx = event.scrollingDeltaX, dy = event.scrollingDeltaY
                if scrolling == nil, desk.plot == .time, abs(dy) > abs(dx), event.momentumPhase.isEmpty {
                    zoomChannel = desk.primary
                }
                if let name = zoomChannel, desk.plot == .time {
                    // Ignore inertia and lock the axis so a diagonal gesture cannot pan too.
                    guard event.momentumPhase.isEmpty, dy != 0, name == desk.primary,
                          let lane = Lane.make(desk).first(where: { $0.name == name }) else { return true }
                    var style = desk.vertical[name] ?? .init()
                    style.zoom(delta: event.isDirectionInvertedFromDevice ? -dy : dy, division: lane.division)
                    desk.vertical[name] = style
                    return true
                }
                guard scrolling == desk.plot || abs(dx) > abs(dy), view.travel > 0 else { return false }
                if scrolling != desk.plot {
                    guard event.momentumPhase.isEmpty else { return false }
                    scrolling = desk.plot
                    pan = ScopePan()
                }
                pan.move(&view, deltaX: event.scrollingDeltaX, width: grid.width)
            }
            if view != original {
                if desk.plot == .logic { desk.busView = view }
                else {desk.moveHorizontal(view,panning:event.type != .smartMagnify)}
            }
            return true
        }
    }
}
