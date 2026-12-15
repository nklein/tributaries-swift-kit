import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Logging
import Nklein_TributariesProto_Apple_Swift
import Nklein_TributariesProto_Grpc_SwiftProtobuf
import Synchronization

private let retryFirst: Duration = .milliseconds(250)
private let retryMax: Duration = .seconds(5)

/// An upstream's identity: (data endpoint, instance ID).
struct UpstreamKey: Hashable, Sendable {
    var endpoint: String
    var instanceID: String
}

/// One instance of a sink: its run state, configuration, and upstream
/// subscriptions. Control calls lock briefly and return; each upstream has its
/// own task, which hands every frame straight to the sink.
final class Instance: Sendable {
    let id: String
    let spec: FactorySpec
    let sink: any Sink
    private let logger: Logger
    private let onGone: @Sendable (Instance) -> Void
    private let state: Mutex<State>

    private struct Link {
        var task: Task<Void, Never>?
        var connected = false
        /// Seconds since 1970 when the latest frame arrived.
        var lastFrameReceived: Double?
    }

    private struct State {
        var runState: RunState = .paused
        var config: [String: JSONValue]
        var upstreams: [Tributaries_V1_Upstream] = []
        var order: [UpstreamKey] = []
        var links: [UpstreamKey: Link] = [:]
    }

    init(
        id: String, spec: FactorySpec, sink: any Sink, logger: Logger,
        onGone: @escaping @Sendable (Instance) -> Void
    ) throws {
        self.id = id
        self.spec = spec
        self.sink = sink
        self.logger = logger
        self.onGone = onGone
        let config = try parseConfig(schema: spec.configSchema, text: "{}")
        try sink.configure(config)
        self.state = Mutex(State(config: config))
    }

    var runState: RunState { state.withLock { $0.runState } }

    var config: [String: JSONValue] { state.withLock { $0.config } }

    // MARK: Control: each returns promptly.

    func start() { setRunState(.running) }

    func pause() { setRunState(.paused) }

    private func setRunState(_ new: RunState) {
        let changed = state.withLock { s in
            guard s.runState != new else { return false }
            s.runState = new
            return true
        }
        if changed { sink.runStateChanged(new) }
    }

    func reset() { sink.reset() }

    /// Replaces the configuration. Throws `ConfigError`, changing nothing.
    func configure(_ text: String) throws {
        let config = try parseConfig(schema: spec.configSchema, text: text)
        try sink.configure(config)
        state.withLock { $0.config = config }
    }

    /// Replaces every upstream. Throws `ConfigError`, changing nothing.
    func connect(_ upstreams: [Tributaries_V1_Upstream]) throws {
        let bounds = spec.upstreamBounds
        guard bounds.contains(upstreams.count) else {
            throw ConfigError("\(upstreams.count) upstreams given; \(spec.name) takes \(bounds)")
        }
        var keys: [UpstreamKey] = []
        for upstream in upstreams {
            let port = try? portFromProto(upstream.port)
            guard let port, port.sameType(as: spec.input) else {
                let given = port.map(String.init(describing:)) ?? "nothing"
                throw ConfigError("upstream \(upstream.instanceID) outputs \(given); \(spec.name) takes \(spec.input)")
            }
            guard !upstream.dataEndpoint.isEmpty else {
                throw ConfigError("upstream \(upstream.instanceID) has no data_endpoint")
            }
            let key = UpstreamKey(endpoint: upstream.dataEndpoint, instanceID: upstream.instanceID)
            guard !keys.contains(key) else {
                throw ConfigError("upstream \(upstream.instanceID) at \(upstream.dataEndpoint) is listed twice")
            }
            keys.append(key)
        }

        state.withLock { s in
            for (key, link) in s.links where !keys.contains(key) {
                link.task?.cancel()
                s.links[key] = nil
            }
            for key in keys where s.links[key] == nil {
                var link = Link()
                link.task = Task { [weak self] in await self?.follow(key) }
                s.links[key] = link
            }
            s.order = keys
            s.upstreams = upstreams
        }
    }

    func upstreamStatuses() -> [Tributaries_V1_UpstreamStatus] {
        state.withLock { s in
            zip(s.order, s.upstreams).map { key, upstream in
                let link = s.links[key] ?? Link()
                var status = Tributaries_V1_UpstreamStatus()
                status.upstream = upstream
                status.state = link.connected ? .connected : .connecting
                if let received = link.lastFrameReceived {
                    status.lastFrameReceived = timestamp(received)
                }
                return status
            }
        }
    }

    /// Marks the instance exiting and cleans up after the caller responds.
    func beginExit() {
        let tasks: [Task<Void, Never>]? = state.withLock { s in
            guard s.runState != .exiting else { return nil }
            s.runState = .exiting
            let tasks = s.links.values.compactMap(\.task)
            s.links = [:]
            return tasks
        }
        guard let tasks else { return }
        Task {
            await Task.yield()  // let the Exit response go out first
            for task in tasks { task.cancel() }
            for task in tasks { await task.value }
            await sink.exit()
            onGone(self)
        }
    }

    // MARK: Upstreams

    private func follow(_ key: UpstreamKey) async {
        var delay = retryFirst
        var reported = false
        while !Task.isCancelled {
            let attemptStart = Date().timeIntervalSince1970
            let problem: String
            do {
                try await subscribe(key)
                problem = "ended its stream"
            } catch is CancellationError {
                return
            } catch let error as RPCError where error.code == .cancelled && Task.isCancelled {
                return
            } catch {
                problem = "failed: \(describe(error))"
            }
            guard !Task.isCancelled else { return }
            // Keep the last input; a failed upstream is not an empty frame.
            let gotFrames = state.withLock { s -> Bool in
                s.links[key]?.connected = false
                return (s.links[key]?.lastFrameReceived ?? 0) >= attemptStart
            }
            if gotFrames { delay = retryFirst; reported = false }
            if !reported {
                logger.warning("\(id): upstream \(key.instanceID) at \(key.endpoint) \(problem); retrying")
                reported = true
            }
            try? await Task.sleep(for: delay)
            delay = min(delay * 2, retryMax)
        }
    }

    private func subscribe(_ key: UpstreamKey) async throws {
        let (host, port) = try parseEndpoint(key.endpoint)
        let transport = try HTTP2ClientTransport.Posix(
            target: .dns(host: host, port: port),
            transportSecurity: .plaintext
        )
        try await withGRPCClient(transport: transport) { client in
            let stream = Tributaries_V1_StreamService.Client(wrapping: client)
            var request = Tributaries_V1_SubscribeRequest()
            request.instanceID = key.instanceID
            request.subscriberInstanceID = id
            try await stream.subscribe(request) { response in
                // The response arrives once the upstream sends its headers,
                // which may be well before its first frame.
                if case .success = response.accepted {
                    self.state.withLock { $0.links[key]?.connected = true }
                }
                for try await message in response.messages {
                    self.received(message.frame, from: key)
                }
            }
        }
    }

    private func received(_ frame: Tributaries_V1_Frame, from key: UpstreamKey) {
        let stillWanted = state.withLock { s -> Bool in
            guard s.links[key] != nil else { return false }
            s.links[key]?.connected = true
            s.links[key]?.lastFrameReceived = Date().timeIntervalSince1970
            return true
        }
        guard stillWanted else { return }
        do {
            sink.receive(try snapshot(from: frame, port: spec.input))
        } catch {
            logger.warning("\(id): dropping bad frame from \(key.instanceID): \(error)")
        }
    }
}

/// Splits "host:port" or "[ipv6]:port".
func parseEndpoint(_ endpoint: String) throws -> (host: String, port: Int) {
    guard let colon = endpoint.lastIndex(of: ":"), let port = Int(endpoint[endpoint.index(after: colon)...]) else {
        throw ConfigError("endpoint \(endpoint) should be host:port")
    }
    var host = String(endpoint[..<colon])
    if host.hasPrefix("["), host.hasSuffix("]") { host = String(host.dropFirst().dropLast()) }
    return (host, port)
}

func describe(_ error: any Error) -> String {
    if let rpc = error as? RPCError { return "\(rpc.code) \(rpc.message)" }
    return String(describing: error)
}
