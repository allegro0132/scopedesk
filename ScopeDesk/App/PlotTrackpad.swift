import SwiftUI

/// Observe only the plot under the pointer. SwiftUI still owns clicks, cursor
/// drags and pinch gestures. No system-wide event tap or accessibility access.
struct PlotTrackpad: NSViewRepresentable {
    let desk: DeskModel

    func makeNSView(context: Context) -> Receiver { Receiver() }
    func updateNSView(_ view: Receiver, context: Context) { view.desk = desk }
    static func dismantleNSView(_ view: Receiver, coordinator: ()) { view.detach() }

    final class Receiver: NSView {
        weak var desk: DeskModel?
        private var monitor: Any?
        private var pan = ScopePan()
        private var scrolling: DeskPlot?

        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            detach()
            guard window != nil else { return }
            monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .swipe, .smartMagnify, .keyDown]) {
                [weak self] event in
                self?.handle(event) == true ? nil : event
            }
        }

        func detach() {
            if let monitor { NSEvent.removeMonitor(monitor) }
            monitor = nil
            scrolling = nil
        }

        private func handle(_ event: NSEvent) -> Bool {
            guard let desk, let window, event.window === window, window.attachedSheet == nil,
                  !isHiddenOrHasHiddenAncestor, !visibleRect.isEmpty else { return false }
            let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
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
            let original = desk.plot == .logic ? desk.busView : desk.viewport
            var view = original
            if event.type == .smartMagnify {
                scrolling = nil
                if view.travel == 0 { view.magnify(2, anchor: grid.fraction(point)) }
                else { view = ScopeViewport(view.bounds) }
            } else {
                guard event.hasPreciseScrollingDeltas else { return false }
                if event.phase.contains(.began) { scrolling = nil }
                guard abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY), view.travel > 0 else { return false }
                if scrolling != desk.plot {
                    guard event.momentumPhase.isEmpty else { return false }
                    scrolling = desk.plot
                    pan = ScopePan()
                }
                pan.move(&view, deltaX: event.scrollingDeltaX, width: grid.width)
            }
            if view != original {
                if desk.plot == .logic { desk.busView = view }
                else { desk.viewport = view }
            }
            return true
        }
    }
}
