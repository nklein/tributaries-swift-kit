import CoreGraphics
import Foundation

/// A pan, zoom, and rotation of a view: a similarity transform from content
/// coordinates (the view's own pixels, before any panning) to where they're
/// shown on screen, `screen = scale · R(angle) · content + offset`.
///
/// It's display state only. A component keeps its data in its own coordinates
/// and uses `apply` to draw and `invert` to turn a click into those coordinates.
public struct ViewTransform: Sendable, Hashable {
    /// Screen pixels per content pixel.
    public var scale: CGFloat
    /// Radians; with y going down, positive turns clockwise on screen.
    public var angle: CGFloat
    /// Where content's origin is shown, in screen pixels.
    public var offset: CGVector

    public init(scale: CGFloat = 1, angle: CGFloat = 0, offset: CGVector = .zero) {
        self.scale = scale
        self.angle = angle
        self.offset = offset
    }

    public static let identity = ViewTransform()

    public var isIdentity: Bool { self == .identity }

    /// Where a content point is shown.
    public func apply(_ p: CGPoint) -> CGPoint {
        let (c, s) = (cos(angle), sin(angle))
        return CGPoint(
            x: scale * (c * p.x - s * p.y) + offset.dx,
            y: scale * (s * p.x + c * p.y) + offset.dy
        )
    }

    /// The content point shown at a screen point.
    public func invert(_ q: CGPoint) -> CGPoint {
        let (c, s) = (cos(angle), sin(angle))
        let x = (q.x - offset.dx) / scale
        let y = (q.y - offset.dy) / scale
        return CGPoint(x: c * x + s * y, y: -s * x + c * y)
    }

    /// The transform that undoes this one.
    public var inverse: ViewTransform {
        // invert(q) = (1/scale) · R(-angle) · q - (1/scale) · R(-angle) · offset
        let o = ViewTransform(scale: 1 / scale, angle: -angle).apply(CGPoint(x: offset.dx, y: offset.dy))
        return ViewTransform(scale: 1 / scale, angle: -angle, offset: CGVector(dx: -o.x, dy: -o.y))
    }

    /// The same transform, for drawing with `GraphicsContext.concatenate`.
    public var affine: CGAffineTransform {
        let (c, s) = (cos(angle), sin(angle))
        return CGAffineTransform(a: scale * c, b: scale * s, c: -scale * s, d: scale * c, tx: offset.dx, ty: offset.dy)
    }

    /// Moves everything on screen by `delta`.
    public func panned(by delta: CGVector) -> ViewTransform {
        var t = self
        t.offset.dx += delta.dx
        t.offset.dy += delta.dy
        return t
    }

    /// Zooms by `factor`, keeping whatever is at `anchor` (a screen point) in place.
    public func zoomed(by factor: CGFloat, about anchor: CGPoint) -> ViewTransform {
        var t = self
        t.scale *= factor
        t.offset = CGVector(
            dx: anchor.x + factor * (offset.dx - anchor.x),
            dy: anchor.y + factor * (offset.dy - anchor.y)
        )
        return t
    }

    /// Turns by `radians`, keeping whatever is at `anchor` (a screen point) in place.
    public func rotated(by radians: CGFloat, about anchor: CGPoint) -> ViewTransform {
        let (c, s) = (cos(radians), sin(radians))
        let (dx, dy) = (offset.dx - anchor.x, offset.dy - anchor.y)
        var t = self
        t.angle += radians
        t.offset = CGVector(dx: anchor.x + c * dx - s * dy, dy: anchor.y + s * dx + c * dy)
        return t
    }
}
