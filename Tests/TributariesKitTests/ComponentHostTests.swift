import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Nklein_TributariesProto_Apple_Swift
import Nklein_TributariesProto_Grpc_SwiftProtobuf
import Synchronization
import Testing

@testable import TributariesKit

// The protocol over real loopback gRPC: a ComponentHost serving one sink
// factory, a fake control plane it registers with, and a fake upstream.

/// Records every call the plumbing makes.
final class RecordingSink: Sink {
    struct Calls {
        var configs: [[String: JSONValue]] = []
        var snapshots: [Snapshot] = []
        var states: [RunState] = []
        var resets = 0
        var exited = false
    }
    let calls = Mutex(Calls())

    func configure(_ config: [String: JSONValue]) throws { calls.withLock { $0.configs.append(config) } }
    func reset() { calls.withLock { $0.resets += 1 } }
    func receive(_ snapshot: Snapshot) { calls.withLock { $0.snapshots.append(snapshot) } }
    func runStateChanged(_ state: RunState) { calls.withLock { $0.states.append(state) } }
    func exit() async { calls.withLock { $0.exited = true } }
}

final class FakeRegistry: Tributaries_V1_RegistryService.SimpleServiceProtocol {
    let registered = Mutex<[(id: String, name: String, endpoint: String)]>([])
    let unregistered = Mutex<[String]>([])

    func registerFactory(
        request: Tributaries_V1_RegisterFactoryRequest, context: ServerContext
    ) async throws -> Tributaries_V1_RegisterFactoryResponse {
        var response = Tributaries_V1_RegisterFactoryResponse()
        response.factoryID = "f\(registered.withLock { $0.count + 1 })"
        registered.withLock { $0.append((response.factoryID, request.info.name, request.factoryEndpoint)) }
        return response
    }

    func unregisterFactory(
        request: Tributaries_V1_UnregisterFactoryRequest, context: ServerContext
    ) async throws -> Tributaries_V1_UnregisterFactoryResponse {
        unregistered.withLock { $0.append(request.factoryID) }
        return .init()
    }
}

/// Streams a frame every 20 ms with whatever entries are set.
final class FakeUpstream: Tributaries_V1_StreamService.SimpleServiceProtocol {
    let entries = Mutex<[(String, [Double])]>([("w1", [0, 6.28])])
    let subscribers = Mutex<[String]>([])

    func subscribe(
        request: Tributaries_V1_SubscribeRequest,
        response: RPCWriter<Tributaries_V1_SubscribeResponse>,
        context: ServerContext
    ) async throws {
        subscribers.withLock { $0.append(request.subscriberInstanceID) }
        var seq: UInt64 = 0
        while !Task.isCancelled {
            seq += 1
            var message = Tributaries_V1_SubscribeResponse()
            message.frame = singleFrame(seq: seq, entries.withLock { $0 })
            try await response.write(message)
            try await Task.sleep(for: .milliseconds(20))
        }
    }
}

/// A gRPC server on a free loopback port.
struct TestServer {
    let server: GRPCServer<HTTP2ServerTransport.Posix>
    let task: Task<Void, Never>
    let endpoint: String

    static func start(_ services: [any RegistrableRPCService]) async throws -> TestServer {
        let transport = HTTP2ServerTransport.Posix(address: .ipv4(host: "127.0.0.1", port: 0), transportSecurity: .plaintext)
        let server = GRPCServer(transport: transport, services: services)
        let task = Task { _ = try? await server.serve() }
        let port = try await transport.listeningAddress.ipv4!.port
        return TestServer(server: server, task: task, endpoint: "127.0.0.1:\(port)")
    }

    func stop() async {
        server.beginGracefulShutdown()
        task.cancel()
        await task.value
    }
}

/// Waits up to `seconds` for `condition` to hold.
func eventually(_ seconds: Double = 5, _ condition: () async -> Bool) async -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if await condition() { return true }
        try? await Task.sleep(for: .milliseconds(20))
    }
    return await condition()
}

/// Calls the host's services over gRPC.
func withHost<R: Sendable>(
    _ endpoint: String,
    _ body: (Tributaries_V1_FactoryService.Client<HTTP2ClientTransport.Posix>,
             Tributaries_V1_InstanceService.Client<HTTP2ClientTransport.Posix>) async throws -> R
) async throws -> R {
    let (host, port) = try parseEndpoint(endpoint)
    let transport = try HTTP2ClientTransport.Posix(target: .ipv4(address: host, port: port), transportSecurity: .plaintext)
    return try await withGRPCClient(transport: transport) { client in
        try await body(.init(wrapping: client), .init(wrapping: client))
    }
}

func code(of body: () async throws -> Void) async -> RPCError.Code? {
    do {
        try await body()
        return nil
    } catch let error as RPCError {
        return error.code
    } catch {
        return .unknown
    }
}

private let testSchema: JSONValue = [
    "type": "object", "additionalProperties": false,
    "properties": ["volume": ["type": "number", "minimum": 0, "maximum": 1, "default": 0.5]],
]

private func upstream(_ endpoint: String, id: String = "kuramoto#1", port: PortSpec = PortSpec(.single, 2)) -> Tributaries_V1_Upstream {
    var upstream = Tributaries_V1_Upstream()
    upstream.dataEndpoint = endpoint
    upstream.instanceID = id
    upstream.port = portToProto(port)
    return upstream
}

private func instance<M: InstanceRequest>(_ type: M.Type, _ id: String) -> M {
    var message = M()
    message.instanceID = id
    return message
}

protocol InstanceRequest: Sendable { init(); var instanceID: String { get set } }
extension Tributaries_V1_StartRequest: InstanceRequest {}
extension Tributaries_V1_PauseRequest: InstanceRequest {}
extension Tributaries_V1_ResetRequest: InstanceRequest {}
extension Tributaries_V1_GetStatusRequest: InstanceRequest {}
extension Tributaries_V1_GetConfigurationRequest: InstanceRequest {}
extension Tributaries_V1_ExitRequest: InstanceRequest {}

@Suite(.serialized)
struct ComponentHostTests {
    @Test func theWholeLifecycle() async throws {
        let registry = FakeRegistry()
        let registryServer = try await TestServer.start([registry])
        let fake = FakeUpstream()
        let upstreamServer = try await TestServer.start([fake])
        let sink = RecordingSink()
        let spec = FactorySpec(
            name: "sink", description: "records", maxInstances: 1, input: PortSpec(.single, 2),
            configSchema: testSchema, make: { _ in sink }
        )
        let host = try ComponentHost(specs: [spec], listen: "127.0.0.1:0", advertiseHost: "127.0.0.1", registry: registryServer.endpoint)
        try await host.start()

        // Registers, giving its own endpoint.
        #expect(await eventually { registry.registered.withLock { $0.count } == 1 })
        #expect(registry.registered.withLock { $0.first?.name } == "sink")
        #expect(registry.registered.withLock { $0.first?.endpoint } == host.endpoint)

        try await withHost(host.endpoint) { factories, instances in
            var describe = Tributaries_V1_DescribeRequest()
            describe.factoryName = "nope"
            #expect(await code { _ = try await factories.describe(describe) } == .notFound)
            describe.factoryName = "sink"
            #expect(try await factories.describe(describe).info.name == "sink")

            // Creates, paused, up to maxInstances.
            var create = Tributaries_V1_CreateInstanceRequest()
            create.factoryName = "sink"
            let created = try await factories.createInstance(create)
            let id = created.instanceID
            #expect(id == "sink#1")
            #expect(created.controlEndpoint == host.endpoint)
            #expect(created.dataEndpoint == "")
            #expect(await code { _ = try await factories.createInstance(create) } == .resourceExhausted)
            #expect(try await instances.getStatus(instance(Tributaries_V1_GetStatusRequest.self, id)).state == .paused)
            #expect(sink.calls.withLock { $0.configs } == [["volume": 0.5]])

            // Connect checks the port and the number of upstreams.
            var connect = Tributaries_V1_ConnectRequest()
            connect.instanceID = id
            connect.upstreams = [upstream(upstreamServer.endpoint, port: PortSpec(.symmetric, 1))]
            #expect(await code { _ = try await instances.connect(connect) } == .invalidArgument)
            connect.upstreams = [upstream(upstreamServer.endpoint), upstream(upstreamServer.endpoint, id: "other#2")]
            #expect(await code { _ = try await instances.connect(connect) } == .invalidArgument)

            // Frames arrive, and the upstream shows as connected.
            connect.upstreams = [upstream(upstreamServer.endpoint)]
            _ = try await instances.connect(connect)
            #expect(await eventually { !sink.calls.withLock { $0.snapshots.isEmpty } })
            #expect(sink.calls.withLock { $0.snapshots.last?.entries } == [.single("w1"): [0, 6.28]])
            #expect(fake.subscribers.withLock { $0 } == [id])
            let status = try await instances.getStatus(instance(Tributaries_V1_GetStatusRequest.self, id))
            #expect(status.upstreams.map(\.state) == [.connected])
            #expect(status.upstreams.first?.hasLastFrameReceived == true)
            #expect(status.upstreams.first?.upstream.instanceID == "kuramoto#1")

            // An entity leaving, and then nobody at all.
            fake.entries.withLock { $0 = [("w1", [1, 6.28]), ("w2", [2, 6.28])] }
            #expect(await eventually { sink.calls.withLock { $0.snapshots.last?.entries.count } == 2 })
            fake.entries.withLock { $0 = [] }
            #expect(await eventually { sink.calls.withLock { $0.snapshots.last?.entries.isEmpty } == true })

            // Configure checks first, then replaces everything.
            var configure = Tributaries_V1_ConfigureRequest()
            configure.instanceID = id
            configure.configuration = "{\"volume\": 2}"
            #expect(await code { _ = try await instances.configure(configure) } == .invalidArgument)
            configure.configuration = "{\"volume\": 0.25}"
            _ = try await instances.configure(configure)
            configure.configuration = "{}"
            _ = try await instances.configure(configure)
            #expect(sink.calls.withLock { $0.configs } == [["volume": 0.5], ["volume": 0.25], ["volume": 0.5]])
            let config = try await instances.getConfiguration(instance(Tributaries_V1_GetConfigurationRequest.self, id))
            #expect(config.configuration == "{\"volume\":0.5}")

            // Start, pause, and reset; repeats change nothing.
            _ = try await instances.start(instance(Tributaries_V1_StartRequest.self, id))
            _ = try await instances.start(instance(Tributaries_V1_StartRequest.self, id))
            _ = try await instances.pause(instance(Tributaries_V1_PauseRequest.self, id))
            _ = try await instances.reset(instance(Tributaries_V1_ResetRequest.self, id))
            #expect(sink.calls.withLock { $0.states } == [.running, .paused])
            #expect(sink.calls.withLock { $0.resets } == 1)

            // The upstream going away shows as connecting, and frames stop.
            await upstreamServer.stop()
            #expect(await eventually {
                let status = try? await instances.getStatus(instance(Tributaries_V1_GetStatusRequest.self, id))
                return status?.upstreams.first?.state == .connecting
            })

            // Exit: the instance goes, and so does its sink.
            _ = try await instances.exit(instance(Tributaries_V1_ExitRequest.self, id))
            #expect(await eventually { sink.calls.withLock { $0.exited } })
            #expect(await eventually { host.instanceIDs.isEmpty })
            #expect(await code { _ = try await instances.start(instance(Tributaries_V1_StartRequest.self, id)) } == .notFound)
            // Room for a new one.
            #expect(try await factories.createInstance(create).instanceID == "sink#2")
        }

        // Stopping unregisters.
        await host.stop()
        #expect(registry.unregistered.withLock { $0 } == ["f1"])
        await registryServer.stop()
    }

    @Test func keepsTryingTheRegistryUntilItAnswers() async throws {
        // Reserve a port, then free it, so nothing is listening there yet.
        let placeholder = try await TestServer.start([])
        let endpoint = placeholder.endpoint
        await placeholder.stop()

        let spec = FactorySpec(name: "sink", description: "", input: PortSpec(.single, 2), make: { _ in RecordingSink() })
        let host = try ComponentHost(specs: [spec], listen: "127.0.0.1:0", advertiseHost: "127.0.0.1", registry: endpoint)
        try await host.start()
        try await Task.sleep(for: .milliseconds(700))

        let registry = FakeRegistry()
        let (h, p) = try parseEndpoint(endpoint)
        let transport = HTTP2ServerTransport.Posix(address: .ipv4(host: h, port: p), transportSecurity: .plaintext)
        let server = GRPCServer(transport: transport, services: [registry])
        let task = Task { _ = try? await server.serve() }
        #expect(await eventually(10) { registry.registered.withLock { $0.count } == 1 })
        await host.stop()
        server.beginGracefulShutdown()
        await task.value
    }

    @Test func refusesDuplicateNamesAndBadSchemas() {
        let make: @Sendable (String) async -> any Sink = { _ in RecordingSink() }
        let spec = FactorySpec(name: "a", description: "", input: PortSpec(.single, 2), make: make)
        #expect(throws: ConfigError.self) { try ComponentHost(specs: [spec, spec]) }
        var bad = spec
        bad.configSchema = ["type": "object", "properties": ["n": ["type": "number", "pattern": "x"]]]
        #expect(throws: ConfigError.self) { try ComponentHost(specs: [bad]) }
    }
}
