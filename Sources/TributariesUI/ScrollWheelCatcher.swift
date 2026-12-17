#if os(macOS)
import AppKit
import SwiftUI

/// Hands scroll-wheel and trackpad scroll events over a view to `onScroll`, since
/// SwiftUI has no scroll gesture, and trackpad twists to `onRotate`, since SwiftUI's
/// `RotateGesture` doesn't reliably get them on the Mac. It sits behind the view
/// and takes no clicks; a local event monitor gives each event to the topmost
/// catcher under the pointer that takes that kind, so an overlay's catcher wins
/// over the tab beneath it.
struct ScrollWheelCatcher: NSViewRepresentable {
    var enabled: Bool
    var rotateEnabled = false
    /// The scroll in points (lines count as 10); whether it's from a trackpad (or
    /// another device with precise deltas) rather than a mouse wheel; and where the
    /// pointer is, with the origin at the top left.
    var onScroll: @MainActor (_ delta: CGVector, _ trackpad: Bool, _ location: CGPoint) -> Void
    /// A twist, in radians clockwise on screen, and where the pointer is.
    var onRotate: (@MainActor (_ radians: CGFloat, _ location: CGPoint) -> Void)?

    func makeNSView(context: Context) -> CatcherView {
        let view = CatcherView()
        updateNSView(view, context: context)
        return view
    }

    func updateNSView(_ view: CatcherView, context: Context) {
        view.enabled = enabled
        view.rotateEnabled = rotateEnabled && onRotate != nil
        view.onScroll = onScroll
        view.onRotate = onRotate
    }

    static func dismantleNSView(_ view: CatcherView, coordinator: ()) {
        view.enabled = false
        view.rotateEnabled = false
    }

    final class CatcherView: NSView {
        var enabled = true
        var rotateEnabled = false
        var onScroll: (@MainActor (CGVector, Bool, CGPoint) -> Void)?
        var onRotate: (@MainActor (CGFloat, CGPoint) -> Void)?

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
        monitor = NSEvent.addLocalMonitorForEvents(matching: [.scrollWheel, .rotate]) { event in
            // Local monitors run on the main thread.
            nonisolated(unsafe) let event = event
            let taken = MainActor.assumeIsolated { ScrollRouter.shared.route(event) }
            return taken ? nil : event
        }
    }

    /// True if a catcher took the event.
    private func route(_ event: NSEvent) -> Bool {
        guard let window = event.window, let root = window.contentView else { return false }
        let rotating = event.type == .rotate
        let candidates = catchers.allObjects.filter { view in
            guard view.window === window, rotating ? view.rotateEnabled : view.enabled,
                  !view.isHiddenOrHasHiddenAncestor
            else { return false }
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
        let location = top.convert(event.locationInWindow, from: nil)
        if rotating {
            // AppKit's rotation is in degrees, counterclockwise; the view's y axis
            // points down, so clockwise on screen is a positive angle.
            top.onRotate?(-CGFloat(event.rotation) * .pi / 180, location)
            return true
        }
        let precise = event.hasPreciseScrollingDeltas
        let scale: CGFloat = precise ? 1 : 10
        top.onScroll?(CGVector(dx: event.scrollingDeltaX * scale, dy: event.scrollingDeltaY * scale), precise, location)
        return true
    }
}
#endif
