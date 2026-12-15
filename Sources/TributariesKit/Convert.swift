import Foundation
import Nklein_TributariesProto_Apple_Swift
import SwiftProtobuf

// Translation between protobuf messages and the plain types in Types.swift.
//
// There is no protovalidate library for Swift, so the rules the .proto files
// state with protovalidate are checked here by hand.

/// A frame doesn't fit its port, or breaks the protocol's rules.
struct FrameError: Error, CustomStringConvertible {
    var description: String
    init(_ description: String) { self.description = description }
}

private let toProtoKind: [KeyKind: Tributaries_V1_KeyKind] = [
    .single: .single,
    .symmetric: .pairSymmetric,
    .asymmetric: .pairAsymmetric,
]

func boundsToProto(_ bounds: Bounds) -> Tributaries_V1_Bounds {
    var message = Tributaries_V1_Bounds()
    message.min = UInt32(bounds.min)
    if let max = bounds.max { message.max = UInt32(max) }
    return message
}

func portToProto(_ port: PortSpec) -> Tributaries_V1_Port {
    var message = Tributaries_V1_Port()
    message.type.keyKind = toProtoKind[port.keyKind]!
    message.type.dimension = UInt32(port.dimension)
    message.entries = boundsToProto(port.entries)
    return message
}

func portFromProto(_ message: Tributaries_V1_Port) throws -> PortSpec {
    let kind: KeyKind
    switch message.type.keyKind {
    case .single: kind = .single
    case .pairSymmetric: kind = .symmetric
    case .pairAsymmetric: kind = .asymmetric
    default: throw FrameError("port has no key kind")
    }
    let entries = Bounds(
        min: Int(message.entries.min),
        max: message.entries.hasMax ? Int(message.entries.max) : nil
    )
    return PortSpec(kind, Int(message.type.dimension), entries: entries)
}

func factoryInfo(_ spec: FactorySpec) -> Tributaries_V1_FactoryInfo {
    var info = Tributaries_V1_FactoryInfo()
    info.name = spec.name
    info.description_p = spec.description
    if let max = spec.maxInstances { info.maxInstances = UInt32(max) }
    if let input = spec.input { info.input = portToProto(input) }
    if let output = spec.output { info.output = portToProto(output) }
    if let upstreams = spec.upstreams { info.upstreams = boundsToProto(upstreams) }
    if let schema = spec.configSchema { info.configurationSchema = schema.serialized() }
    return info
}

func timestamp(_ seconds: Double) -> Google_Protobuf_Timestamp {
    Google_Protobuf_Timestamp(roundingTimeIntervalSince1970: seconds, rule: .toNearestOrAwayFromZero)
}

/// Reads a frame that should fit `port`. Throws `FrameError` if it doesn't.
func snapshot(from frame: Tributaries_V1_Frame, port: PortSpec) throws -> Snapshot {
    var entries: [EntryKey: [Double]] = [:]

    func add(_ key: EntryKey, _ values: [Double]) throws {
        guard values.count == port.dimension else {
            throw FrameError("entry \(key) has \(values.count) values; a \(port) port needs \(port.dimension)")
        }
        guard entries.updateValue(values, forKey: key) == nil else {
            throw FrameError("\(key) appears twice")
        }
    }

    switch (port.keyKind, frame.payload) {
    case let (.single, .entries(list)?):
        for entry in list.entries {
            guard !entry.key.value.isEmpty else { throw FrameError("an entry has an empty key") }
            try add(.single(entry.key.value), entry.values)
        }
    case let (.symmetric, .pairedEntries(list)?), let (.asymmetric, .pairedEntries(list)?):
        let symmetric = port.keyKind == .symmetric
        guard list.symmetric == symmetric else {
            throw FrameError("symmetric flag doesn't match a \(port) port")
        }
        for paired in list.entries {
            let (a, b) = (paired.a.value, paired.b.value)
            guard !a.isEmpty, !b.isEmpty else { throw FrameError("an entry has an empty key") }
            if symmetric, a > b { throw FrameError("symmetric pair (\(a), \(b)) is out of order") }
            try add(.pair(a, b), paired.values)
        }
    case (_, nil):
        throw FrameError("frame has no payload")
    case let (_, payload?):
        throw FrameError("a \(port) port can't take \(payload)")
    }

    let time = frame.hasTime ? frame.time.timeIntervalSince1970 : 0
    return Snapshot(seq: frame.seq, time: time, entries: entries)
}

/// Builds a frame for `port` from a component's entries. Symmetric pairs may be
/// given in either order; they are put in the order the protocol requires.
/// Throws `FrameError` if the entries don't fit the port.
func frame(seq: UInt64, time: Double, entries: [EntryKey: [Double]], port: PortSpec) throws -> Tributaries_V1_Frame {
    func checked(_ key: EntryKey, _ values: [Double]) throws -> [Double] {
        guard values.count == port.dimension else {
            throw FrameError("entry \(key) has \(values.count) values; a \(port) port needs \(port.dimension)")
        }
        return values
    }

    var message = Tributaries_V1_Frame()
    message.seq = seq
    message.time = timestamp(time)

    if port.keyKind == .single {
        var list = Tributaries_V1_EntryList()
        for (key, values) in entries.sorted(by: { $0.key < $1.key }) {
            guard case let .single(id) = key else {
                throw FrameError("key \(key) should be a single ID for a \(port) port")
            }
            guard !id.isEmpty else { throw FrameError("an entry has an empty key") }
            var entry = Tributaries_V1_Entry()
            entry.key.value = id
            entry.values = try checked(key, values)
            list.entries.append(entry)
        }
        message.entries = list
    } else {
        let symmetric = port.keyKind == .symmetric
        var pairs: [EntryKey: [Double]] = [:]
        for (key, values) in entries {
            guard case var .pair(a, b) = key else {
                throw FrameError("key \(key) should be a pair of IDs for a \(port) port")
            }
            guard !a.isEmpty, !b.isEmpty else { throw FrameError("an entry has an empty key") }
            if symmetric, a > b { swap(&a, &b) }  // (a, a), a self-pair, is allowed
            guard pairs.updateValue(try checked(key, values), forKey: .pair(a, b)) == nil else {
                throw FrameError("pair (\(a), \(b)) appears twice")
            }
        }
        var list = Tributaries_V1_PairedEntryList()
        list.symmetric = symmetric
        for (key, values) in pairs.sorted(by: { $0.key < $1.key }) {
            guard case let .pair(a, b) = key else { continue }
            var paired = Tributaries_V1_PairedEntry()
            paired.a.value = a
            paired.b.value = b
            paired.values = values
            list.entries.append(paired)
        }
        message.pairedEntries = list
    }
    return message
}

/// How many entries a frame has.
func entryCount(_ frame: Tributaries_V1_Frame) -> Int {
    switch frame.payload {
    case let .entries(list)?: list.entries.count
    case let .pairedEntries(list)?: list.entries.count
    case nil: 0
    }
}
