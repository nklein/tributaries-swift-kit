import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Nklein_TributariesProto_Apple_Swift
import Nklein_TributariesProto_Grpc_SwiftProtobuf
import Synchronization
import Testing

@testable import TributariesKit

// Models and sources over real loopback gRPC: the compute loop, StreamService,
// and output frames.

/// Outputs ("n", step count), or, given an input, one entry per input ID whose
/// value is how many IDs there are. `bad` makes it output a wrong-sized entry.
final class CountingModel: Model {
    struct Calls {
        var steps = 0
        var lastInputs: [Snapshot?] = []
        var bad = false
        var exited = false
    }
    let calls = Mutex(Calls())

    func configure(_ config: [String: JSONValue]) throws {}
    func reset() {}
    func runStateChanged(_ state: RunState) {}
    func exit() async { calls.withLock { $0.exited = true } }

    func advance(now: Double, inputs: [Snapshot?]) -> [EntryKey: [Double]]? {
        let (steps, bad) = calls.withLock { c in
            c.steps += 1
            c.lastInputs = inputs
            return (c.steps, c.bad)
        }
        if bad { return [.single("n"): [1, 2]] }
        guard let first = inputs.first else { return [.single("n"): [Double(steps)]] }
        guard let input = first else { return nil }
        let ids = input.entries.keys
        return Dictionary(uniqueKeysWithValues: ids.map { ($0, [Double(ids.count)]) })
    }
}

private let rateSchema: JSONValue = [
    "type": "object", "additionalProperties": false,
    "properties": ["rate_hz": ["type": "number", "exclusiveMinimum": 0, "default": 50]],
]

/// Collects the frames one subscriber receives, reading slowly if asked.
final class Collector: Sendable {
    let frames = Mutex<[Tributaries_V1_Frame]>([])
    let accepted = Mutex(false)
    let ended = Mutex(false)
    let task: Mutex<Task<Void, Never>?> = Mutex(nil)

    static func subscribe(
        _ endpoint: String, _ instanceID: String, as subscriber: String, delay: Duration = .zero
    ) -> Collector {
        let collector = Collector()
        let task = Task {
            do {
                let (host, port) = try parseEndpoint(endpoint)
                let transport = try HTTP2ClientTransport.Posix(
                    target: .ipv4(address: host, port: port), transportSecurity: .plaintext)
                try await withGRPCClient(transport: transport) { client in
                    var request = Tributaries_V1_SubscribeRequest()
                    request.instanceID = instanceID
                    request.subscriberInstanceID = subscriber
                    try await Tributaries_V1_StreamService.Client(wrapping: client).subscribe(request) { response in
                        if case .success = response.accepted { collector.accepted.withLock { $0 = true } }
                        for try await message in response.messages {
                            collector.frames.withLock { $0.append(message.frame) }
                            if delay > .zero { try await Task.sleep(for: delay) }
                        }
                    }
                }
            } catch {}
            collector.ended.withLock { $0 = true }
        }
        collector.task.withLock { $0 = task }
        return collector
    }

    var count: Int { frames.withLock { $0.count } }
    var seqs: [UInt64] { frames.withLock { $0.map(\.seq) } }
    func stop() { task.withLock { $0?.cancel() } }
}

private func hasEntryList(_ frame: Tributaries_V1_Frame) -> Bool {
    if case .entries? = frame.payload { true } else { false }
}

private func request<M: InstanceRequest>(_ type: M.Type, _ id: String) -> M {
    var message = M()
    message.instanceID = id
    return message
}

@Suite(.serialized)
struct ModelTests {
    @Test func aSourceStreamsFramesToSubscribers() async throws {
        let model = CountingModel()
        let spec = FactorySpec(
            name: "counter", description: "counts", input: nil, output: PortSpec(.single, 1),
            configSchema: rateSchema, makeModel: { _ in model }
        )
        let host = try ComponentHost(specs: [spec], listen: "127.0.0.1:0", advertiseHost: "127.0.0.1")
        try await host.start()

        try await withHost(host.endpoint) { factories, instances in
            var describe = Tributaries_V1_DescribeRequest()
            describe.factoryName = "counter"
            let info = try await factories.describe(describe).info
            #expect(info.hasOutput && !info.hasInput)
            #expect(info.output.type.dimension == 1)

            var create = Tributaries_V1_CreateInstanceRequest()
            create.factoryName = "counter"
            let created = try await factories.createInstance(create)
            let id = created.instanceID
            #expect(created.dataEndpoint == host.endpoint)

            // A source takes no upstreams.
            var connect = Tributaries_V1_ConnectRequest()
            connect.instanceID = id
            connect.upstreams = [Tributaries_V1_Upstream()]
            #expect(await code { _ = try await instances.connect(connect) } == .invalidArgument)

            // Subscribed while paused: connected, listed, and no frames.
            let fast = Collector.subscribe(host.endpoint, id, as: "fast#1")
            #expect(await eventually { fast.accepted.withLock { $0 } })
            var status = try await instances.getStatus(request(Tributaries_V1_GetStatusRequest.self, id))
            #expect(status.subscribers.map(\.instanceID) == ["fast#1"])
            #expect(status.subscribers.first?.peer.isEmpty == false)
            #expect(status.subscribers.first?.hasSubscribedAt == true)
            try await Task.sleep(for: .milliseconds(100))
            #expect(fast.count == 0)
            #expect(model.calls.withLock { $0.steps } == 0)

            // Running: frames numbered one apart, stamped with the time.
            _ = try await instances.start(request(Tributaries_V1_StartRequest.self, id))
            #expect(await eventually { fast.count >= 5 })
            let seqs = fast.seqs
            #expect(seqs == Array(seqs[0]...seqs[0] + UInt64(seqs.count - 1)))
            let first = try #require(fast.frames.withLock { $0.first })
            #expect(abs(first.time.timeIntervalSince1970 - Date().timeIntervalSince1970) < 5)
            #expect(first.entries.entries.map(\.key.value) == ["n"])
            status = try await instances.getStatus(request(Tributaries_V1_GetStatusRequest.self, id))
            #expect(status.entryCount == 1)

            // A slow subscriber skips frames and doesn't hold up the fast one.
            let slow = Collector.subscribe(host.endpoint, id, as: "slow#1", delay: .milliseconds(300))
            #expect(await eventually { slow.count >= 1 })  // the latest frame, at once
            let fastBefore = fast.count
            try await Task.sleep(for: .milliseconds(1000))
            #expect(fast.count - fastBefore >= 25)  // 50 Hz for a second, give or take
            #expect(slow.count <= 6)
            // Its frames aren't skipped here, though: HTTP/2's receive buffers
            // hold them in order until they fill. `aSubscriberKeepsOnlyTheNewestFrame`
            // checks the server's own one-frame buffer.
            status = try await instances.getStatus(request(Tributaries_V1_GetStatusRequest.self, id))
            #expect(Set(status.subscribers.map(\.instanceID)) == ["fast#1", "slow#1"])

            // A subscriber that leaves is no longer listed.
            slow.stop()
            #expect(await eventually {
                let s = try? await instances.getStatus(request(Tributaries_V1_GetStatusRequest.self, id))
                return s?.subscribers.map(\.instanceID) == ["fast#1"]
            })

            // rate_hz applies while running.
            var configure = Tributaries_V1_ConfigureRequest()
            configure.instanceID = id
            configure.configuration = "{\"rate_hz\": 5}"
            _ = try await instances.configure(configure)
            try await Task.sleep(for: .milliseconds(200))
            let slowerBefore = fast.count
            try await Task.sleep(for: .milliseconds(1000))
            #expect((3...8).contains(fast.count - slowerBefore))

            // Paused: no more frames.
            _ = try await instances.pause(request(Tributaries_V1_PauseRequest.self, id))
            try await Task.sleep(for: .milliseconds(300))
            let pausedAt = fast.count
            try await Task.sleep(for: .milliseconds(500))
            #expect(fast.count == pausedAt)

            // Output that doesn't fit the port is dropped, and the loop goes on.
            configure.configuration = "{\"rate_hz\": 50}"
            _ = try await instances.configure(configure)
            model.calls.withLock { $0.bad = true }
            _ = try await instances.start(request(Tributaries_V1_StartRequest.self, id))
            let stepsBefore = model.calls.withLock { $0.steps }
            #expect(await eventually { model.calls.withLock { $0.steps } > stepsBefore + 5 })
            #expect(fast.count == pausedAt)
            model.calls.withLock { $0.bad = false }
            #expect(await eventually { fast.count > pausedAt })

            // Exit ends every subscriber's stream.
            _ = try await instances.exit(request(Tributaries_V1_ExitRequest.self, id))
            #expect(await eventually { fast.ended.withLock { $0 } })
            #expect(await eventually { model.calls.withLock { $0.exited } })
            #expect(await eventually { host.instanceIDs.isEmpty })
        }
        await host.stop()
    }

    @Test func aSubscriberKeepsOnlyTheNewestFrame() async throws {
        let model = CountingModel()
        let spec = FactorySpec(
            name: "counter", description: "", input: nil, output: PortSpec(.single, 1),
            configSchema: rateSchema, makeModel: { _ in model }
        )
        let host = try ComponentHost(specs: [spec], listen: "127.0.0.1:0", advertiseHost: "127.0.0.1")
        let instance = try await host.createInstance(spec)
        let frames = instance.frames(subscriberInstanceID: "", peer: "")
        instance.start()
        // Read nothing for a while, at 50 Hz, then one frame: the newest.
        try await Task.sleep(for: .milliseconds(500))
        var iterator = frames.makeAsyncIterator()
        let first = try #require(await iterator.next())
        #expect(first.seq >= 15)
        let second = try #require(await iterator.next())
        #expect(second.seq == first.seq + 1)
        instance.beginExit()
        #expect(await iterator.next() == nil)  // exiting ends the stream
        await host.stop()
    }

    @Test func aModelSeesTheLatestInput() async throws {
        let fake = FakeUpstream()
        let upstreamServer = try await TestServer.start([fake])
        let model = CountingModel()
        let spec = FactorySpec(
            name: "model", description: "", input: PortSpec(.single, 2), output: PortSpec(.single, 1),
            configSchema: rateSchema, makeModel: { _ in model }
        )
        let host = try ComponentHost(specs: [spec], listen: "127.0.0.1:0", advertiseHost: "127.0.0.1")
        try await host.start()

        try await withHost(host.endpoint) { factories, instances in
            var create = Tributaries_V1_CreateInstanceRequest()
            create.factoryName = "model"
            let id = try await factories.createInstance(create).instanceID
            let out = Collector.subscribe(host.endpoint, id, as: "")
            _ = try await instances.start(request(Tributaries_V1_StartRequest.self, id))

            // Before any upstream: it steps with no inputs at all.
            #expect(await eventually { model.calls.withLock { $0.steps } > 0 })
            #expect(model.calls.withLock { $0.lastInputs.isEmpty })

            var upstream = Tributaries_V1_Upstream()
            upstream.dataEndpoint = upstreamServer.endpoint
            upstream.instanceID = "dots#1"
            upstream.port = portToProto(PortSpec(.single, 2))
            var connect = Tributaries_V1_ConnectRequest()
            connect.instanceID = id
            connect.upstreams = [upstream]
            _ = try await instances.connect(connect)

            fake.entries.withLock { $0 = [("w1", [0, 0]), ("w2", [1, 1])] }
            #expect(await eventually {
                out.frames.withLock { $0.last?.entries.entries.map(\.key.value) } == ["w1", "w2"]
            })
            #expect(out.frames.withLock { $0.last?.entries.entries.first?.values } == [2])

            // Nobody there: an empty frame, with its payload set.
            fake.entries.withLock { $0 = [] }
            #expect(await eventually {
                out.frames.withLock { f in f.last.map { hasEntryList($0) && $0.entries.entries.isEmpty } } == true
            })

            // An upstream that goes away keeps its last input.
            await upstreamServer.stop()
            let steps = model.calls.withLock { $0.steps }
            #expect(await eventually { model.calls.withLock { $0.steps } > steps + 3 })
            #expect(model.calls.withLock { $0.lastInputs.first??.entries.isEmpty } == true)

            _ = try await instances.exit(request(Tributaries_V1_ExitRequest.self, id))
        }
        await host.stop()
    }

    @Test func subscribingNeedsAnInstanceWithAnOutput() async throws {
        let spec = FactorySpec(name: "sink", description: "", input: PortSpec(.single, 2), make: { _ in RecordingSink() })
        let host = try ComponentHost(specs: [spec], listen: "127.0.0.1:0", advertiseHost: "127.0.0.1")
        try await host.start()
        let id = try await withHost(host.endpoint) { factories, _ in
            var create = Tributaries_V1_CreateInstanceRequest()
            create.factoryName = "sink"
            return try await factories.createInstance(create).instanceID
        }

        func subscribeCode(_ instanceID: String) async -> RPCError.Code? {
            await code {
                let (h, p) = try parseEndpoint(host.endpoint)
                let transport = try HTTP2ClientTransport.Posix(target: .ipv4(address: h, port: p), transportSecurity: .plaintext)
                try await withGRPCClient(transport: transport) { client in
                    var request = Tributaries_V1_SubscribeRequest()
                    request.instanceID = instanceID
                    try await Tributaries_V1_StreamService.Client(wrapping: client).subscribe(request) { response in
                        for try await _ in response.messages {}
                    }
                }
            }
        }
        #expect(await subscribeCode(id) == .failedPrecondition)
        #expect(await subscribeCode("nope") == .notFound)
        await host.stop()
    }
}

@Suite struct FrameBuildingTests {
    @Test func singleEntriesAreSortedByID() throws {
        let built = try frame(seq: 3, time: 10.5, entries: [.single("b"): [2], .single("a"): [1]], port: PortSpec(.single, 1))
        #expect(built.seq == 3)
        #expect(built.time.timeIntervalSince1970 == 10.5)
        #expect(built.entries.entries.map(\.key.value) == ["a", "b"])
        #expect(try snapshot(from: built, port: PortSpec(.single, 1)).entries == [.single("a"): [1], .single("b"): [2]])
    }

    @Test func noEntriesStillSetsThePayload() throws {
        #expect(hasEntryList(try frame(seq: 1, time: 0, entries: [:], port: PortSpec(.single, 2))))
        if case .pairedEntries? = try frame(seq: 1, time: 0, entries: [:], port: PortSpec(.symmetric, 1)).payload {} else {
            Issue.record("no paired-entries payload")
        }
    }

    @Test func symmetricPairsAreOrdered() throws {
        let built = try frame(
            seq: 1, time: 0, entries: [.pair("b", "a"): [1], .pair("c", "c"): [0]], port: PortSpec(.symmetric, 1))
        #expect(built.pairedEntries.symmetric)
        #expect(built.pairedEntries.entries.map { [$0.a.value, $0.b.value] } == [["a", "b"], ["c", "c"]])
        #expect(throws: FrameError.self) {
            try frame(seq: 1, time: 0, entries: [.pair("a", "b"): [1], .pair("b", "a"): [2]], port: PortSpec(.symmetric, 1))
        }
    }

    @Test func asymmetricPairsKeepTheirOrder() throws {
        let built = try frame(
            seq: 1, time: 0, entries: [.pair("b", "a"): [1], .pair("a", "b"): [2]], port: PortSpec(.asymmetric, 1))
        #expect(!built.pairedEntries.symmetric)
        #expect(built.pairedEntries.entries.map(\.values) == [[2], [1]])
    }

    @Test func entriesMustFitThePort() {
        #expect(throws: FrameError.self) { try frame(seq: 1, time: 0, entries: [.single("a"): [1, 2]], port: PortSpec(.single, 1)) }
        #expect(throws: FrameError.self) { try frame(seq: 1, time: 0, entries: [.pair("a", "b"): [1]], port: PortSpec(.single, 1)) }
        #expect(throws: FrameError.self) { try frame(seq: 1, time: 0, entries: [.single("a"): [1]], port: PortSpec(.symmetric, 1)) }
        #expect(throws: FrameError.self) { try frame(seq: 1, time: 0, entries: [.single(""): [1]], port: PortSpec(.single, 1)) }
    }
}
