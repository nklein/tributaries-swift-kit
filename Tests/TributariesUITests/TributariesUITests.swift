import CoreGraphics
import Testing

@testable import TributariesUI

struct IDColorTests {
    @Test func crc32MatchesTheStandardCheckValue() {
        #expect(crc32("123456789") == 0xCBF4_3926)
        #expect(crc32("") == 0)
    }

    /// The same IDs and colors as tests/gui/test_view.py in tributaries-base-components,
    /// and the README example in tributaries-proto: change all of them together.
    @Test(arguments: [("d1", 22, "#f28f55"), ("w1", 100, "#89f255"), ("w2", 190, "#55d8f2")])
    func matchesTheOtherComponents(id: String, degrees: Int, color: String) {
        #expect(IDColor.hue(for: id) == Double(degrees) / 360)
        #expect(IDColor.hex(for: id) == color)
    }

    @Test func hexRoundTrips() {
        #expect(RGB(hex: "#f28f55")?.hex == "#f28f55")
        #expect(RGB(hex: "000000") == RGB(red: 0, green: 0, blue: 0))
        #expect(RGB(hex: "#12345") == nil)
        #expect(RGB(hex: "#gggggg") == nil)
    }
}

private func close(_ a: CGPoint, _ b: CGPoint, within tolerance: CGFloat = 1e-9) -> Bool {
    abs(a.x - b.x) <= tolerance && abs(a.y - b.y) <= tolerance
}

struct ViewTransformTests {
    static let transforms: [ViewTransform] = [
        .identity,
        ViewTransform(scale: 2.5, angle: 0.7, offset: CGVector(dx: 30, dy: -12)),
        ViewTransform(scale: 0.01, angle: -3, offset: CGVector(dx: -400, dy: 1e3)),
        ViewTransform.identity.zoomed(by: 3, about: CGPoint(x: 5, y: 9)).rotated(by: 1, about: CGPoint(x: -2, y: 4)),
    ]
    static let points = [CGPoint(x: 0, y: 0), CGPoint(x: 1, y: -1), CGPoint(x: 123.5, y: 77), CGPoint(x: -0.001, y: 5e4)]

    @Test(arguments: transforms)
    func invertUndoesApply(t: ViewTransform) {
        for p in Self.points {
            #expect(close(t.invert(t.apply(p)), p, within: 1e-6 * max(1, abs(p.x), abs(p.y))))
            #expect(close(t.apply(t.invert(p)), p, within: 1e-6 * max(1, abs(p.x), abs(p.y))))
        }
    }

    @Test(arguments: transforms)
    func inverseIsTheInverse(t: ViewTransform) {
        for p in Self.points {
            #expect(close(t.inverse.apply(p), t.invert(p), within: 1e-6 * max(1, abs(p.x), abs(p.y))))
        }
    }

    @Test(arguments: transforms)
    func affineMatchesApply(t: ViewTransform) {
        for p in Self.points {
            #expect(close(p.applying(t.affine), t.apply(p), within: 1e-6 * max(1, abs(p.x), abs(p.y))))
        }
    }

    @Test func zoomAndRotateKeepTheAnchorInPlace() {
        let t = ViewTransform(scale: 1.5, angle: 0.3, offset: CGVector(dx: 10, dy: 20))
        let anchor = CGPoint(x: 200, y: 150)
        let under = t.invert(anchor)
        #expect(close(t.zoomed(by: 4, about: anchor).apply(under), anchor, within: 1e-9))
        #expect(close(t.rotated(by: 2, about: anchor).apply(under), anchor, within: 1e-9))
    }

    @Test func panMovesEverything() {
        let t = ViewTransform.identity.panned(by: CGVector(dx: 3, dy: -4))
        #expect(t.apply(CGPoint(x: 1, y: 1)) == CGPoint(x: 4, y: -3))
    }
}

struct UnitSquareTests {
    @Test func theLongerSideSpansZeroToOne() {
        let wide = UnitSquare(size: CGSize(width: 800, height: 400))
        #expect(wide.toView(CGPoint(x: 1, y: 0.5)) == CGPoint(x: 800, y: 400))
        #expect(wide.toUnit(CGPoint(x: 400, y: 100)) == CGPoint(x: 0.5, y: 0.125))
        #expect(wide.visible == CGRect(x: 0, y: 0, width: 1, height: 0.5))

        let tall = UnitSquare(size: CGSize(width: 300, height: 600))
        #expect(tall.toView(CGPoint(x: 0.5, y: 1)) == CGPoint(x: 300, y: 600))
        #expect(tall.toUnit(CGPoint(x: 150, y: 150)) == CGPoint(x: 0.25, y: 0.25))
        #expect(tall.visible == CGRect(x: 0, y: 0, width: 0.5, height: 1))
    }

    @Test func changingTheShorterSideMovesNothing() {
        let p = CGPoint(x: 0.3, y: 0.2)
        #expect(UnitSquare(size: CGSize(width: 800, height: 400)).toView(p)
            == UnitSquare(size: CGSize(width: 800, height: 700)).toView(p))
    }

    @Test func roundTrips() {
        let square = UnitSquare(size: CGSize(width: 1024, height: 333))
        let p = CGPoint(x: 0.123, y: 0.31)
        #expect(close(square.toUnit(square.toView(p)), p))
    }
}
