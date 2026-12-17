#if os(macOS)
import AppKit
import SwiftUI

/// Hands scroll-wheel events over a view to `onScroll`, since SwiftUI has no
/// scroll-wheel gesture. It sits behind the view and takes no clicks; a local
/// event monitor gives each scroll to the topmost enabled catcher under the
/// pointer, so an overlay's catcher wins over the tab beneath it.
struct ScrollWheelCatcher: NSViewRepresentable {
    var enabled: Bool
    /// The vertical scroll in points (lines count as 10), and where the pointer
    /// is, with the origin at the top left.
    var onScroll: @MainActor (_ deltaY: CGFloat, _ location: CGPoint) -> Void

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.enabled = enabled
        view.onScroll = onScroll
    }

    static func dismantleNSView(_ view: CatcherView, coordinator: ()) {
        view.enabled = false
    }

    final class CatcherView: NSView {
        var enabled = true
        var onScroll: (@MainActor (CGFloat, CGPoint) -> Void)?

        override var isFlipped: Bool { true }

        // Clicks and drags go to the SwiftUI view in front.
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if window != nil { ScrollRouter.shared.add(self) }
        }
    }
}

/// The one event monitor, shared by every catcher.
@MainActor
private final class ScrollRouter {
    static let shared = ScrollRouter()
    private let catchers = NSHashTable<ScrollWheelCatcher.CatcherView>.weakObjects()
    private var monitor: Any?

    func add(_ view: ScrollWheelCatcher.CatcherView) {
        catchers.add(view)
        guard monitor == nil else { return }
        monitor = NSEvent.addLocalMonitorForEvents(matching: .scrollWheel) { event in
            // Local monitors run on the main thread.
            nonisolated(unsafe) let event = event
            let taken = MainActor.assumeIsolated { ScrollRouter.shared.route(event) }
            return taken ? nil : event
        }
    }

    /// True if a catcher took the event.
    private func route(_ event: NSEvent) -> Bool {
        guard let window = event.window, let root = window.contentView else { return false }
        let candidates = catchers.allObjects.filter { view in
            guard view.window === window, view.enabled, !view.isHiddenOrHasHiddenAncestor else { return false }
            return view.bounds.contains(view.convert(event.locationInWindow, from: nil))
        }
        guard !candidates.isEmpty else { return false }
        // Later in a depth-first walk is drawn on top.
        var order: [ObjectIdentifier: Int] = [:]
        var stack = [root]
        while let view = stack.popLast() {
            order[ObjectIdentifier(view)] = order.count
            stack.append(contentsOf: view.subviews.reversed())
        }
        guard let top = candidates.max(by: { (order[ObjectIdentifier($0)] ?? -1) < (order[ObjectIdentifier($1)] ?? -1) })
        else { return false }
        let delta = event.hasPreciseScrollingDeltas ? event.scrollingDeltaY : event.scrollingDeltaY * 10
        top.onScroll?(delta, top.convert(event.locationInWindow, from: nil))
        return true
    }
}
#endif
