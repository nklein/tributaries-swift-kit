import CoreGraphics

/// The mapping every windowed Tributaries component uses between positions and
/// pixels: the origin is at the top left, y goes down, and the view's longer side
/// spans 0 to 1. Pixel (px, py) is the point (px/s, py/s), where s = max(width,
/// height). Resizing never changes a point's coordinates, only where it's drawn.
/// See "Components with windows" in tributaries-base-components' README.
public struct UnitSquare: Sendable, Hashable {
    public var size: CGSize

    public init(size: CGSize) {
        self.size = size
    }

    /// Pixels per unit: the longer side.
    public var scale: CGFloat { max(size.width, size.height, 1) }

    /// The pixel for a point in the unit square.
    public func toView(_ point: CGPoint) -> CGPoint {
        CGPoint(x: point.x * scale, y: point.y * scale)
    }

    /// The point in the unit square at a pixel.
    public func toUnit(_ pixel: CGPoint) -> CGPoint {
        CGPoint(x: pixel.x / scale, y: pixel.y / scale)
    }

    /// The visible part of the unit square, in unit coordinates.
    public var visible: CGRect {
        CGRect(x: 0, y: 0, width: size.width / scale, height: size.height / scale)
    }
}
