import SwiftUI

/// Which gestures `viewTransformGestures` responds to.
public struct ViewTransformGestureOptions: Sendable, Hashable {
    /// One-finger or mouse drag pans.
    public var pan = true
    /// On a Mac, a two-finger trackpad scroll pans. Apart from `pan`, so that a view
    /// whose drags do something else, such as dots, can still pan.
    public var scrollPans = true
    /// Pinch, and on a Mac a mouse wheel, zooms about the pointer.
    public var zoom = true
    /// A two-finger twist rotates (on a Mac, a trackpad twist).
    public var rotate = true
    /// Double-click or double-tap goes back to `.identity`.
    public var resetOnDoubleTap = true
    /// Limits on `ViewTransform.scale`.
    public var minScale: CGFloat = 0.05
    public var maxScale: CGFloat = 1e6

    public init(
        pan: Bool = true, scrollPans: Bool = true, zoom: Bool = true, rotate: Bool = true, resetOnDoubleTap: Bool = true,
        minScale: CGFloat = 0.05, maxScale: CGFloat = 1e6
    ) {
        self.pan = pan
        self.scrollPans = scrollPans
        self.zoom = zoom
        self.rotate = rotate
        self.resetOnDoubleTap = resetOnDoubleTap
        self.minScale = minScale
        self.maxScale = maxScale
    }
}

extension View {
    /// Drives a `ViewTransform` from drag and trackpad scroll (pan), pinch and the
    /// mouse wheel (zoom about the pointer), a two-finger twist (rotate), and double-click or
    /// double-tap (reset). A view that's `.disabled(true)` takes none of these.
    public func viewTransformGestures(
        _ transform: Binding<ViewTransform>, options: ViewTransformGestureOptions = .init()
    ) -> some View {
        modifier(ViewTransformGestureModifier(transform: transform, options: options))
    }
}

struct ViewTransformGestureModifier: ViewModifier {
    @Binding var transform: ViewTransform
    let options: ViewTransformGestureOptions
    @Environment(\.isEnabled) private var isEnabled

    @State private var lastTranslation: CGSize?
    @State private var lastMagnification: CGFloat?
    @State private var lastRotation: Angle?

    private func zoom(by factor: CGFloat, about anchor: CGPoint) {
        let bounded = min(options.maxScale, max(options.minScale, transform.scale * factor)) / transform.scale
        guard bounded.isFinite, bounded > 0 else { return }
        transform = transform.zoomed(by: bounded, about: anchor)
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                let last = lastTranslation ?? .zero
                lastTranslation = value.translation
                guard options.pan else { return }
                transform = transform.panned(
                    by: CGVector(dx: value.translation.width - last.width, dy: value.translation.height - last.height)
                )
            }
            .onEnded { _ in lastTranslation = nil }
    }

    private var magnify: some Gesture {
        MagnifyGesture()
            .onChanged { value in
                let last = lastMagnification ?? 1
                lastMagnification = value.magnification
                guard options.zoom, last > 0 else { return }
                zoom(by: value.magnification / last, about: value.startLocation)
            }
            .onEnded { _ in lastMagnification = nil }
    }

    private var rotation: some Gesture {
        RotateGesture()
            .onChanged { value in
                let last = lastRotation ?? .zero
                lastRotation = value.rotation
                guard options.rotate else { return }
                transform = transform.rotated(by: (value.rotation - last).radians, about: value.startLocation)
            }
            .onEnded { _ in lastRotation = nil }
    }

    func body(content: Content) -> some View {
        content
            .contentShape(Rectangle())
            .gesture(drag, including: isEnabled && options.pan ? .all : .subviews)
            .simultaneousGesture(magnify, including: isEnabled && options.zoom ? .all : .subviews)
            #if os(iOS)
            .simultaneousGesture(rotation, including: isEnabled && options.rotate ? .all : .subviews)
            #endif
            .simultaneousGesture(
                TapGesture(count: 2).onEnded { transform = .identity },
                including: isEnabled && options.resetOnDoubleTap ? .all : .subviews
            )
            #if os(macOS)
            .background {
                // On the Mac, a trackpad twist comes through here too.
                ScrollWheelCatcher(
                    enabled: isEnabled && (options.zoom || options.scrollPans), rotateEnabled: isEnabled && options.rotate,
                    onScroll: { delta, trackpad, location in
                        // A trackpad scrolls in two dimensions, so it pans, as in Maps;
                        // a wheel scrolls in one, so it zooms.
                        if trackpad {
                            if options.scrollPans { transform = transform.panned(by: delta) }
                        } else if options.zoom {
                            zoom(by: exp(delta.dy * 0.01), about: location)
                        }
                    },
                    onRotate: { radians, location in transform = transform.rotated(by: radians, about: location) }
                )
            }
            #endif
    }
}
