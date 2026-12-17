import GRPCCore
import GRPCNIOTransportHTTP2
import Logging
import Nklein_TributariesProto_Apple_Swift
import Nklein_TributariesProto_Grpc_SwiftProtobuf
import Synchronization

/// A process hosting one or more factories on one port.
///
/// Serves FactoryService, InstanceService, and StreamService together, using the
/// "shared" layout: every instance's control and data endpoints are the host's
/// endpoint, and calls are routed by factory name or instance ID.
///
///     let host = try ComponentHost(specs: [spec], registry: "localhost:5700")
///     try await host.start()
///     ...
///     await host.stop()
public final class ComponentHost: Sendable {
    public let specs: [String: FactorySpec]
    private let infos: [String: Tributaries_V1_FactoryInfo]
    private let listen: String
    private let advertiseHost: String
    private let registry: String?
    let logger: Logger
    private let state = Mutex(State())

    private struct State {
        var instances: [String: Instance] = [:]
        /// Creations in progress, per factory, counted against maxInstances.
        var creating: [String: Int] = [:]
        var nextID = 1
        var endpoint = ""
        var server: GRPCServer<HTTP2ServerTransport.Posix>?
        var serving: Task<Void, Never>?
        var registrar: Registrar?
    }

    public init(
        specs: [FactorySpec],
        listen: String = "[::]:0",
        advertiseHost: String = "localhost",
        registry: String? = nil,
        logger: Logger = Logger(label: "tributaries")
    ) throws {
        var byName: [String: FactorySpec] = [:]
        for spec in specs {
            guard byName.updateValue(spec, forKey: spec.name) == nil else {
                throw ConfigError("Factory names must be unique; repeated: \(spec.name)")
            }
            if let schema = spec.configSchema { try checkSchema(schema) }
        }
        self.specs = byName
        self.infos = byName.mapValues(factoryInfo)
        self.listen = listen
        self.advertiseHost = advertiseHost
        self.registry = registry
        self.logger = logger
    }

    /// The endpoint the control plane reaches this host at, once started.
    public var endpoint: String { state.withLock { $0.endpoint } }

    /// Every live instance, by ID.
    public var instanceIDs: [String] { state.withLock { Array($0.instances.keys) } }

    /// Starts serving, then registers each factory in the background.
    public func start() async throws {
        let (host, port) = try parseEndpoint(listen)
        let address: GRPCNIOTransportCore.SocketAddress =
            host.contains(":") ? .ipv6(host: host, port: port) : .ipv4(host: host, port: port)
        let transport = HTTP2ServerTransport.Posix(address: address, transportSecurity: .plaintext)
        let server = GRPCServer(
            transport: transport,
            services: [FactoryServiceImpl(host: self), InstanceServiceImpl(host: self), StreamServiceImpl(host: self)]
        )
        let serving = Task { [logger] in
            do { try await server.serve() } catch { logger.error("Server stopped: \(describe(error))") }
        }
        let bound: Int
        do {
            let listening = try await transport.listeningAddress
            bound = listening.ipv4?.port ?? listening.ipv6?.port ?? port
        } catch {
            serving.cancel()
            throw ConfigError("Couldn't listen on \(listen): \(describe(error))")
        }
        let endpoint = "\(advertiseHost):\(bound)"
        logger.info("Serving \(specs.count) factories at \(endpoint)")

        var registrar: Registrar?
        if let registry {
            let infos = specs.keys.sorted().compactMap { self.infos[$0] }
            registrar = try Registrar(registry: registry, infos: infos, factoryEndpoint: endpoint, logger: logger)
        }
        state.withLock { s in
            s.endpoint = endpoint
            s.server = server
            s.serving = serving
            s.registrar = registrar
        }
        registrar?.start()
    }

    /// Unregisters every factory, exits every instance, and stops serving.
    public func stop() async {
        let (registrar, instances, server, serving) = state.withLock { s in
            defer { s.registrar = nil; s.server = nil; s.serving = nil }
            return (s.registrar, Array(s.instances.values), s.server, s.serving)
        }
        await registrar?.stop()
        for instance in instances { instance.beginExit() }
        // Wait for the instances to finish exiting, so their windows and audio close.
        for _ in 0..<200 where !state.withLock({ $0.instances.isEmpty }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        server?.beginGracefulShutdown()
        await serving?.value
    }

    // MARK: Used by the services

    func spec(named name: String) throws -> FactorySpec {
        guard let spec = specs[name] else {
            throw RPCError(code: .notFound, message: "no factory named \"\(name)\" here")
        }
        return spec
    }

    func info(named name: String) -> Tributaries_V1_FactoryInfo { infos[name]! }

    func createInstance(_ spec: FactorySpec) async throws -> Instance {
        let id = try state.withLock { s -> String in
            let live = s.instances.values.count { $0.spec.name == spec.name } + s.creating[spec.name, default: 0]
            if let max = spec.maxInstances, live >= max {
                throw RPCError(
                    code: .resourceExhausted,
                    message: "\(spec.name) already has its maximum of \(max) instances"
                )
            }
            s.creating[spec.name, default: 0] += 1
            defer { s.nextID += 1 }
            return "\(spec.name)#\(s.nextID)"
        }
        defer { state.withLock { $0.creating[spec.name, default: 1] -= 1 } }

        let behavior = await spec.make(id)
        let instance: Instance
        do {
            instance = try Instance(id: id, spec: spec, behavior: behavior, logger: logger) { [weak self] gone in
                self?.forget(gone)
            }
        } catch {
            await behavior.component.exit()
            throw RPCError(code: .internalError, message: "\(spec.name)'s default configuration is invalid: \(error)")
        }
        state.withLock { $0.instances[id] = instance }
        logger.info("Created \(id)")
        return instance
    }

    private func forget(_ instance: Instance) {
        state.withLock { _ = $0.instances.removeValue(forKey: instance.id) }
        logger.info("\(instance.id) exited")
    }

    func instance(_ id: String, allowExiting: Bool = false) throws -> Instance {
        guard let instance = state.withLock({ $0.instances[id] }) else {
            throw RPCError(code: .notFound, message: "no instance \"\(id)\" here")
        }
        if instance.runState == .exiting, !allowExiting {
            throw RPCError(code: .failedPrecondition, message: "instance \"\(id)\" is exiting")
        }
        return instance
    }
}

// MARK: - Services

private struct FactoryServiceImpl: Tributaries_V1_FactoryService.SimpleServiceProtocol {
    let host: ComponentHost

    func describe(
        request: Tributaries_V1_DescribeRequest, context: ServerContext
    ) async throws -> Tributaries_V1_DescribeResponse {
        let spec = try host.spec(named: request.factoryName)
        var response = Tributaries_V1_DescribeResponse()
        response.info = host.info(named: spec.name)
        return response
    }

    func createInstance(
        request: Tributaries_V1_CreateInstanceRequest, context: ServerContext
    ) async throws -> Tributaries_V1_CreateInstanceResponse {
        let instance = try await host.createInstance(try host.spec(named: request.factoryName))
        var response = Tributaries_V1_CreateInstanceResponse()
        response.instanceID = instance.id
        response.controlEndpoint = host.endpoint
        response.dataEndpoint = instance.spec.output == nil ? "" : host.endpoint  // a sink has no output
        return response
    }
}

private struct InstanceServiceImpl: Tributaries_V1_InstanceService.SimpleServiceProtocol {
    let host: ComponentHost

    private func invalid<T>(_ body: () throws -> T) throws -> T {
        do {
            return try body()
        } catch let error as ConfigError {
            throw RPCError(code: .invalidArgument, message: error.description)
        }
    }

    func start(request: Tributaries_V1_StartRequest, context: ServerContext) async throws -> Tributaries_V1_StartResponse {
        try host.instance(request.instanceID).start()
        return .init()
    }

    func pause(request: Tributaries_V1_PauseRequest, context: ServerContext) async throws -> Tributaries_V1_PauseResponse {
        try host.instance(request.instanceID).pause()
        return .init()
    }

    func reset(request: Tributaries_V1_ResetRequest, context: ServerContext) async throws -> Tributaries_V1_ResetResponse {
        try host.instance(request.instanceID).reset()
        return .init()
    }

    func connect(
        request: Tributaries_V1_ConnectRequest, context: ServerContext
    ) async throws -> Tributaries_V1_ConnectResponse {
        let instance = try host.instance(request.instanceID)
        try invalid { try instance.connect(request.upstreams) }
        return .init()
    }

    func getStatus(
        request: Tributaries_V1_GetStatusRequest, context: ServerContext
    ) async throws -> Tributaries_V1_GetStatusResponse {
        let instance = try host.instance(request.instanceID, allowExiting: true)
        var response = Tributaries_V1_GetStatusResponse()
        response.state = switch instance.runState {
        case .paused: .paused
        case .running: .running
        case .exiting: .exiting
        }
        response.upstreams = instance.upstreamStatuses()
        response.entryCount = UInt32(instance.entryCount)
        response.subscribers = instance.subscriberStatuses()
        return response
    }

    func getConfiguration(
        request: Tributaries_V1_GetConfigurationRequest, context: ServerContext
    ) async throws -> Tributaries_V1_GetConfigurationResponse {
        let instance = try host.instance(request.instanceID)
        var response = Tributaries_V1_GetConfigurationResponse()
        response.configuration = JSONValue.object(instance.config).serialized()
        return response
    }

    func configure(
        request: Tributaries_V1_ConfigureRequest, context: ServerContext
    ) async throws -> Tributaries_V1_ConfigureResponse {
        let instance = try host.instance(request.instanceID)
        try invalid { try instance.configure(request.configuration) }
        return .init()
    }

    func exit(request: Tributaries_V1_ExitRequest, context: ServerContext) async throws -> Tributaries_V1_ExitResponse {
        try host.instance(request.instanceID).beginExit()
        return .init()
    }
}

private struct StreamServiceImpl: Tributaries_V1_StreamService.SimpleServiceProtocol {
    let host: ComponentHost

    func subscribe(
        request: Tributaries_V1_SubscribeRequest,
        response: RPCWriter<Tributaries_V1_SubscribeResponse>,
        context: ServerContext
    ) async throws {
        // The response headers have already gone out by the time this runs, so
        // the subscriber counts as connected even before the first frame.
        let instance = try host.instance(request.instanceID)
        guard instance.spec.output != nil else {
            throw RPCError(code: .failedPrecondition, message: "instance \"\(request.instanceID)\" has no output")
        }
        for await frame in instance.frames(subscriberInstanceID: request.subscriberInstanceID, peer: context.remotePeer) {
            var message = Tributaries_V1_SubscribeResponse()
            message.frame = frame
            try await response.write(message)
        }
    }
}
