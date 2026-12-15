// Plain types that components use instead of the generated protobuf messages.

/// How many IDs each entry has, and whether pairs are listed once or both ways.
public enum KeyKind: String, Sendable, Hashable {
    /// One ID per entry, such as a person.
    case single
    /// Two IDs per entry, each unordered pair listed once with a <= b.
    case symmetric
    /// Two IDs per entry, with (a, b) and (b, a) listed separately.
    case asymmetric
}

/// A range of counts. `max == nil` means unbounded.
public struct Bounds: Sendable, Hashable, CustomStringConvertible {
    public var min: Int
    public var max: Int?

    public init(min: Int, max: Int? = nil) {
        self.min = min
        self.max = max
    }

    public static func exactly(_ n: Int) -> Bounds { Bounds(min: n, max: n) }

    public func contains(_ n: Int) -> Bool {
        n >= min && (max.map { n <= $0 } ?? true)
    }

    public var description: String {
        switch max {
        case nil: "\(min) or more"
        case min?: "\(min)"
        case let max?: "\(min) to \(max)"
        }
    }
}

/// What a port carries: the key kind, values per entry, and how many entries a
/// frame may have.
public struct PortSpec: Sendable, Hashable, CustomStringConvertible {
    public var keyKind: KeyKind
    public var dimension: Int
    public var entries: Bounds

    public init(_ keyKind: KeyKind, _ dimension: Int, entries: Bounds = Bounds(min: 0)) {
        self.keyKind = keyKind
        self.dimension = dimension
        self.entries = entries
    }

    /// Whether frames from one port fit the other, ignoring entry bounds.
    public func sameType(as other: PortSpec) -> Bool {
        keyKind == other.keyKind && dimension == other.dimension
    }

    public var description: String { "\(keyKind.rawValue)/\(dimension)" }
}

/// An entry's key: one ID, or a pair of IDs.
public enum EntryKey: Sendable, Hashable, Comparable, CustomStringConvertible {
    case single(String)
    case pair(String, String)

    public var description: String {
        switch self {
        case let .single(id): id
        case let .pair(a, b): "\(a)~\(b)"
        }
    }

    public static func < (lhs: EntryKey, rhs: EntryKey) -> Bool {
        switch (lhs, rhs) {
        case let (.single(a), .single(b)): a < b
        case let (.pair(a1, b1), .pair(a2, b2)): (a1, b1) < (a2, b2)
        case (.single, .pair): true
        case (.pair, .single): false
        }
    }
}

/// One input frame, as a component sees it: every entry that exists now.
public struct Snapshot: Sendable, Equatable {
    public var seq: UInt64
    /// When the data was true, in seconds since 1970.
    public var time: Double
    public var entries: [EntryKey: [Double]]

    public init(seq: UInt64, time: Double, entries: [EntryKey: [Double]]) {
        self.seq = seq
        self.time = time
        self.entries = entries
    }
}

/// An instance's run state.
public enum RunState: String, Sendable {
    case paused
    case running
    case exiting
}
