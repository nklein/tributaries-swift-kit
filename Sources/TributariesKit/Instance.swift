import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2
import Logging
import Nklein_TributariesProto_Apple_Swift
import Nklein_TributariesProto_Grpc_SwiftProtobuf
import Synchronization

private let retryFirst: Duration = .milliseconds(250)
private let retryMax: Duration = .seconds(5)
private let defaultRateHz = 30.0

/// An upstream's identity: (data endpoint, instance ID).
struct UpstreamKey: Hashable, Sendable {
    var endpoint: String
    var instanceID: String
}

/// One instance of a component: its run state, configuration, upstream
/// subscriptions, and, for a model, its compute loop and output subscribers.
///
/// Control calls lock briefly and return. Each upstream has its own task, which
/// hands every frame straight to a sink, or keeps only the latest for a model.
/// A model's compute loop runs on its own clock, reading the latest inputs. Each
/// subscriber has its own one-frame buffer, so a slow one only skips frames.
final class Instance: Sendable {
    let id: String
    let spec: FactorySpec
    let behavior: Behavior
    private let logger: Logger
    private let onGone: @Sendable (Instance) -> Void
    private let state: Mutex<State>

    private struct Link {
        var task: Task<Void, Never>?
        var connected = false
        /// Seconds since 1970 when the latest frame arrived.
        var lastFrameReceived: Double?
        /// The latest frame, for a model.
        var latest: Snapshot?
    }

    private struct Subscriber {
        var instanceID: String
        var peer: String
        /// Seconds since 1970.
        var since: Double
        var continuation: AsyncStream<Tributaries_V1_Frame>.Continuation
    }

    private struct State {
        var runState: RunState = .paused
        var config: [String: JSONValue]
        var upstreams: [Tributaries_V1_Upstream] = []
        var order: [UpstreamKey] = []
        var links: [UpstreamKey: Link] = [:]
        var subscribers: [UInt64: Subscriber] = [:]
        var nextSubscriber: UInt64 = 0
        var lastFrame: Tributaries_V1_Frame?
        var compute: Task<Void, Never>?
    }

    init(
        id: String, spec: FactorySpec, behavior: Behavior, logger: Logger,
        onGone: @escaping @Sendable (Instance) -> Void
    ) throws {
        self.id = id
        self.spec = spec
        self.behavior = behavior
        self.logger = logger
        self.onGone = onGone
        let config = try parseConfig(schema: spec.configSchema, text: "{}")
        try behavior.component.configure(config)
        self.state = Mutex(State(config: config))
        if case let .model(model) = behavior, let output = spec.output {
            // The task holds the instance until beginExit cancels it.
            let task = Task { [weak self] in
                guard let self else { return }
                await self.compute(model, output)
            }
            state.withLock { $0.compute = task }
        }
    }

    private var component: any Component { behavior.component }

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
        if changed { component.runStateChanged(new) }
    }

    func reset() { component.reset() }

    /// Replaces the configuration. Throws `ConfigError`, changing nothing.
    func configure(_ text: String) throws {
        let config = try parseConfig(schema: spec.configSchema, text: text)
        try component.configure(config)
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
            guard let input = spec.input else {
                throw ConfigError("\(spec.name) takes no input")
            }
            let port = try? portFromProto(upstream.port)
            guard let port, port.sameType(as: input) else {
                let given = port.map(String.init(describing:)) ?? "nothing"
                throw ConfigError("upstream \(upstream.instanceID) outputs \(given); \(spec.name) takes \(input)")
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

    /// Every open subscriber stream, oldest first.
    func subscriberStatuses() -> [Tributaries_V1_Subscriber] {
        state.withLock { s in
            s.subscribers.sorted { $0.key < $1.key }.map { _, subscriber in
                var status = Tributaries_V1_Subscriber()
                status.instanceID = subscriber.instanceID
                status.peer = subscriber.peer
                status.subscribedAt = timestamp(subscriber.since)
                return status
            }
        }
    }

    /// Entries in the most recent output frame.
    var entryCount: Int { state.withLock { s in s.lastFrame.map(TributariesKit.entryCount) ?? 0 } }

    /// Marks the instance exiting and cleans up after the caller responds.
    func beginExit() {
        let ending: (tasks: [Task<Void, Never>], streams: [AsyncStream<Tributaries_V1_Frame>.Continuation])? =
            state.withLock { s in
                guard s.runState != .exiting else { return nil }
                s.runState = .exiting
                let tasks = s.links.values.compactMap(\.task) + [s.compute].compactMap { $0 }
                let streams = s.subscribers.values.map(\.continuation)
                s.links = [:]
                s.compute = nil
                return (tasks, streams)
            }
        guard let ending else { return }
        Task {
            await Task.yield()  // let the Exit response go out first
            // Finished outside the lock: finishing runs onTermination, which locks.
            for stream in ending.streams { stream.finish() }
            for task in ending.tasks { task.cancel() }
            for task in ending.tasks { await task.value }
            await component.exit()
            onGone(self)
        }
    }

    // MARK: Output

    /// This instance's output frames, for one subscriber, until the instance
    /// exits or the subscriber stops reading. It holds only the newest frame
    /// not yet read, so a slow reader skips frames. The subscriber is listed in
    /// `subscriberStatuses()` meanwhile.
    func frames(subscriberInstanceID: String, peer: String) -> AsyncStream<Tributaries_V1_Frame> {
        let (stream, continuation) = AsyncStream.makeStream(
            of: Tributaries_V1_Frame.self, bufferingPolicy: .bufferingNewest(1)
        )
        let token: UInt64? = state.withLock { s in
            guard s.runState != .exiting else { return nil }
            let token = s.nextSubscriber
            s.nextSubscriber += 1
            s.subscribers[token] = Subscriber(
                instanceID: subscriberInstanceID, peer: peer,
                since: Date().timeIntervalSince1970, continuation: continuation
            )
            // A new subscriber to a running instance gets the latest frame at once.
            if s.runState == .running, let last = s.lastFrame { continuation.yield(last) }
            return token
        }
        guard let token else {
            continuation.finish()
            return stream
        }
        continuation.onTermination = { [weak self] _ in
            _ = self?.state.withLock { $0.subscribers.removeValue(forKey: token) }
        }
        return stream
    }

    private func publish(_ frame: Tributaries_V1_Frame) {
        let streams = state.withLock { s in
            s.lastFrame = frame
            return s.subscribers.values.map(\.continuation)
        }
        for stream in streams { stream.yield(frame) }
    }

    // MARK: Compute

    /// Seconds between steps, from `rate_hz` in the configuration.
    private var period: Double {
        let rate = config["rate_hz"]?.doubleValue ?? defaultRateHz
        return rate > 0 ? 1 / rate : 1 / defaultRateHz
    }

    /// Steps the model on its clock while running. Missed ticks are skipped
    /// rather than run in a burst to catch up.
    private func compute(_ model: any Model, _ output: PortSpec) async {
        let clock = ContinuousClock()
        var next = clock.now
        var seq: UInt64 = 0
        while !Task.isCancelled {
            next = max(next.advanced(by: .seconds(period)), clock.now)
            do { try await Task.sleep(until: next, clock: clock) } catch { return }
            let (running, inputs) = state.withLock { s in
                (s.runState == .running, s.order.map { s.links[$0]?.latest })
            }
            guard running else { continue }
            let now = Date().timeIntervalSince1970
            guard let entries = model.advance(now: now, inputs: inputs) else { continue }
            do {
                let message = try frame(seq: seq + 1, time: now, entries: entries, port: output)
                seq += 1
                publish(message)
            } catch {
                logger.warning("\(id): emitting nothing this step: \(error)")
            }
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
        guard stillWanted, let input = spec.input else { return }
        do {
            let snapshot = try snapshot(from: frame, port: input)
            switch behavior {
            case let .sink(sink): sink.receive(snapshot)
            case .model: state.withLock { $0.links[key]?.latest = snapshot }
            }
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
