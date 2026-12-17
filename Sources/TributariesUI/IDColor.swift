import SwiftUI

/// An ID's color, the same in every Tributaries component that draws IDs (see
/// "Colors" in tributaries-proto's README): in HSV, the hue is the CRC-32 (the
/// zlib and PNG one) of the ID's UTF-8 bytes, mod 360 degrees, with saturation
/// 0.65 and value 0.95. "d1" is hue 22°, #f28f55.
public enum IDColor {
    /// The saturation of every ID's color.
    public static let saturation = 0.65
    /// The brightness (HSV value) of every ID's color.
    public static let brightness = 0.95

    /// An ID's hue, from 0 to 1.
    public static func hue(for id: String) -> Double {
        Double(crc32(id) % 360) / 360
    }

    /// An ID's color.
    public static func color(for id: String) -> Color {
        Color(hue: hue(for: id), saturation: saturation, brightness: brightness)
    }

    /// An ID's color as sRGB components from 0 to 1, for code that isn't SwiftUI,
    /// such as a shader's uniforms.
    public static func rgb(for id: String) -> RGB {
        RGB(hue: hue(for: id), saturation: saturation, value: brightness)
    }

    /// An ID's color as "#rrggbb", rounding as Python's `round` does (half to
    /// even), to match tributaries-base-components' `color_for`.
    public static func hex(for id: String) -> String {
        rgb(for: id).hex
    }
}

/// A color as sRGB components from 0 to 1.
public struct RGB: Sendable, Hashable {
    public var red: Double
    public var green: Double
    public var blue: Double

    public init(red: Double, green: Double, blue: Double) {
        self.red = red
        self.green = green
        self.blue = blue
    }

    /// From HSV, each from 0 to 1.
    public init(hue: Double, saturation: Double, value: Double) {
        let h = (hue - hue.rounded(.down)) * 6
        let i = Int(h) % 6
        let f = h - Double(Int(h))
        let p = value * (1 - saturation)
        let q = value * (1 - saturation * f)
        let t = value * (1 - saturation * (1 - f))
        (red, green, blue) = [(value, t, p), (q, value, p), (p, value, t), (p, q, value), (t, p, value), (value, p, q)][i]
    }

    /// Parses "#rrggbb" or "rrggbb".
    public init?(hex: String) {
        let digits = hex.hasPrefix("#") ? hex.dropFirst() : Substring(hex)
        guard digits.count == 6, let n = UInt32(digits, radix: 16) else { return nil }
        red = Double((n >> 16) & 0xFF) / 255
        green = Double((n >> 8) & 0xFF) / 255
        blue = Double(n & 0xFF) / 255
    }

    public var hex: String {
        "#" + [red, green, blue].map { component in
            let byte = Int((min(1, max(0, component)) * 255).rounded(.toNearestOrEven))
            let digits = String(byte, radix: 16)
            return digits.count == 1 ? "0" + digits : digits
        }.joined()
    }

    public var color: Color { Color(.sRGB, red: red, green: green, blue: blue) }
}

private let crcTable: [UInt32] = (0..<256).map { n in
    var c = UInt32(n)
    for _ in 0..<8 { c = c & 1 == 1 ? 0xEDB8_8320 ^ (c >> 1) : c >> 1 }
    return c
}

/// CRC-32 (the zlib and PNG one) of a string's UTF-8 bytes.
public func crc32(_ text: String) -> UInt32 {
    var crc: UInt32 = 0xFFFF_FFFF
    for byte in text.utf8 {
        crc = crcTable[Int((crc ^ UInt32(byte)) & 0xFF)] ^ (crc >> 8)
    }
    return crc ^ 0xFFFF_FFFF
}
