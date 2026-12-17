import SwiftUI

/// Something an instance shows: its view, and how it wants to be shown. The host
/// decides where: a window of its own in a standalone app, or a tab or an overlay
/// in the shared app.
public struct Surface: Identifiable {
    public enum Role: Sendable, Hashable {
        /// The main thing on screen, such as a visualizer: a window, or a tab.
        case content
        /// Drawn over whatever content is showing, such as the dots source.
        case overlay
    }

    /// The instance ID, which names the surface until it's removed.
    public var id: String
    public var title: String
    public var role: Role
    /// The size to open a window at, where there are windows.
    public var preferredSize: CGSize
    public var view: AnyView

    public init<V: View>(
        id: String, title: String? = nil, role: Role = .content,
        preferredSize: CGSize = CGSize(width: 700, height: 500), @ViewBuilder view: () -> V
    ) {
        self.id = id
        self.title = title ?? id
        self.role = role
        self.preferredSize = preferredSize
        self.view = AnyView(view())
    }
}

/// Where instances show their surfaces. A component's spec is built by a
/// function that takes one, such as `makeMetronomeSpec(surfaces:)`: the
/// component calls `show` when it's made and `remove` when it exits.
@MainActor
public protocol SurfaceHost: AnyObject, Sendable {
    func show(_ surface: Surface)
    func remove(id: String)
}
