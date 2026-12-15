import Nklein_TributariesProto_Apple_Swift
import Testing

@testable import TributariesKit

func singleFrame(seq: UInt64 = 1, _ entries: [(String, [Double])]) -> Tributaries_V1_Frame {
    var frame = Tributaries_V1_Frame()
    frame.seq = seq
    frame.time = timestamp(1_700_000_000.25)
    var list = Tributaries_V1_EntryList()
    list.entries = entries.map { id, values in
        var entry = Tributaries_V1_Entry()
        entry.key.value = id
        entry.values = values
        return entry
    }
    frame.entries = list
    return frame
}

private func pairFrame(symmetric: Bool, _ pairs: [(String, String)]) -> Tributaries_V1_Frame {
    var frame = Tributaries_V1_Frame()
    var list = Tributaries_V1_PairedEntryList()
    list.symmetric = symmetric
    list.entries = pairs.map { a, b in
        var entry = Tributaries_V1_PairedEntry()
        entry.a.value = a
        entry.b.value = b
        entry.values = [1]
        return entry
    }
    frame.pairedEntries = list
    return frame
}

private func problem(_ frame: Tributaries_V1_Frame, _ port: PortSpec) -> String? {
    do {
        _ = try snapshot(from: frame, port: port)
        return nil
    } catch {
        return String(describing: error)
    }
}

struct ConvertTests {
    @Test func readsSingleEntries() throws {
        let s = try snapshot(from: singleFrame(seq: 7, [("w1", [1, 2]), ("w2", [3, 4])]), port: PortSpec(.single, 2))
        #expect(s.seq == 7)
        #expect(s.time == 1_700_000_000.25)
        #expect(s.entries == [.single("w1"): [1, 2], .single("w2"): [3, 4]])
    }

    @Test func anEmptyListMeansNobody() throws {
        #expect(try snapshot(from: singleFrame([]), port: PortSpec(.single, 2)).entries.isEmpty)
    }

    @Test func refusesFramesThatDoNotFit() {
        let port = PortSpec(.single, 2)
        #expect(problem(singleFrame([("w1", [1])]), port) == "entry w1 has 1 values; a single/2 port needs 2")
        #expect(problem(singleFrame([("w1", [1, 2]), ("w1", [3, 4])]), port) == "w1 appears twice")
        #expect(problem(singleFrame([("", [1, 2])]), port) == "an entry has an empty key")
        #expect(problem(Tributaries_V1_Frame(), port) == "frame has no payload")
        #expect(problem(pairFrame(symmetric: true, [("a", "b")]), port)?.hasPrefix("a single/2 port can't take") == true)
    }

    @Test func readsPairsAndChecksTheirOrder() throws {
        let symmetric = PortSpec(.symmetric, 1)
        let s = try snapshot(from: pairFrame(symmetric: true, [("a", "a"), ("a", "b")]), port: symmetric)
        #expect(s.entries == [.pair("a", "a"): [1], .pair("a", "b"): [1]])
        #expect(problem(pairFrame(symmetric: true, [("b", "a")]), symmetric) == "symmetric pair (b, a) is out of order")
        #expect(problem(pairFrame(symmetric: false, [("a", "b")]), symmetric) == "symmetric flag doesn't match a symmetric/1 port")
        #expect(problem(pairFrame(symmetric: false, [("b", "a")]), PortSpec(.asymmetric, 1)) == nil)
    }

    @Test func describesAFactory() {
        let spec = FactorySpec(
            name: "thing", description: "does things", maxInstances: 2, input: PortSpec(.single, 2),
            configSchema: ["type": "object"], make: { _ in fatalError() }
        )
        let info = factoryInfo(spec)
        #expect(info.name == "thing")
        #expect(info.maxInstances == 2)
        #expect(info.input.type.keyKind == .single)
        #expect(info.input.type.dimension == 2)
        #expect(!info.hasOutput)
        #expect(!info.hasUpstreams)  // the protocol's default: one
        #expect(info.configurationSchema == "{\"type\":\"object\"}")
    }

    @Test func splitsEndpoints() throws {
        #expect(try parseEndpoint("localhost:5700") == ("localhost", 5700))
        #expect(try parseEndpoint("[::1]:80") == ("::1", 80))
        #expect(throws: ConfigError.self) { try parseEndpoint("localhost") }
    }
}
