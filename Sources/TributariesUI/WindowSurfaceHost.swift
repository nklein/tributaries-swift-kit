#if os(macOS)
import AppKit
import SwiftUI

/// Shows each surface in a window of its own, as the standalone apps do. The
/// control plane decides when an instance goes, so the windows have no close
/// button. An overlay gets an ordinary window too, on black, since an overlay
/// draws on a clear background.
@MainActor
public final class WindowSurfaceHost: SurfaceHost {
    private var windows: [String: NSWindow] = [:]
    private var opened = 0

    public init() {}

    public func show(_ surface: Surface) {
        windows[surface.id]?.close()
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: surface.preferredSize),
            styleMask: [.titled, .resizable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        window.title = surface.title
        window.isReleasedWhenClosed = false
        let view = surface.role == .overlay ? AnyView(surface.view.background(.black)) : surface.view
        window.contentView = NSHostingView(rootView: view)
        window.center()
        // Cascade, so several instances don't hide each other.
        let offset = CGFloat(opened % 8) * 30
        window.setFrameOrigin(NSPoint(x: window.frame.origin.x + offset, y: window.frame.origin.y - offset))
        opened += 1
        // Show it even if the app isn't active, as when started from a script.
        window.orderFrontRegardless()
        NSApp.activate()
        windows[surface.id] = window
    }

    public func remove(id: String) {
        windows.removeValue(forKey: id)?.close()
    }

    /// The IDs of the surfaces showing now.
    public var ids: [String] { Array(windows.keys) }
}
#endif
