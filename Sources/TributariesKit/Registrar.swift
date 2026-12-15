import GRPCCore
import GRPCNIOTransportHTTP2
import Logging
import Nklein_TributariesProto_Apple_Swift
import Nklein_TributariesProto_Grpc_SwiftProtobuf
import Synchronization

private let retryFirst: Duration = .milliseconds(500)
private let retryMax: Duration = .seconds(10)
private let callTimeout: Duration = .seconds(5)

/// Registers each factory with the control plane, retrying until it answers,
/// and unregisters them on stop.
final class Registrar: Sendable {
    let registry: String
    private let infos: [Tributaries_V1_FactoryInfo]
    private let factoryEndpoint: String
    private let logger: Logger
    private let client: GRPCClient<HTTP2ClientTransport.Posix>
    private let factoryIDs = Mutex<[(name: String, id: String)]>([])
    private let tasks = Mutex<[Task<Void, Never>]>([])

    init(registry: String, infos: [Tributaries_V1_FactoryInfo], factoryEndpoint: String, logger: Logger) throws {
        self.registry = registry
        self.infos = infos
        self.factoryEndpoint = factoryEndpoint
        self.logger = logger
        let (host, port) = try parseEndpoint(registry)
        self.client = GRPCClient(
            transport: try HTTP2ClientTransport.Posix(
                target: .dns(host: host, port: port),
                transportSecurity: .plaintext
            )
        )
    }

    func start() {
        let connections = Task { [client] in _ = try? await client.runConnections() }
        let registering = Task { await self.registerAll() }
        tasks.withLock { $0 = [connections, registering] }
    }

    func stop() async {
        let running = tasks.withLock { $0 }
        running.last?.cancel()
        await running.last?.value

        let registry = Tributaries_V1_RegistryService.Client(wrapping: client)
        for (name, id) in factoryIDs.withLock({ $0 }) {
            var request = Tributaries_V1_UnregisterFactoryRequest()
            request.factoryID = id
            do {
                _ = try await registry.unregisterFactory(request, options: Self.options)
            } catch let error as RPCError where error.code == .unavailable {
                // The registry is gone, for example because it exited first.
                logger.debug("Registry at \(self.registry) is gone; not unregistering: \(error.message)")
                break  // the rest would fail the same way
            } catch let error as RPCError where error.code == .notFound {
                logger.debug("Registry has already forgotten \(name)")
            } catch {
                logger.warning("Couldn't unregister \(name): \(describe(error))")
            }
        }
        factoryIDs.withLock { $0 = [] }
        client.beginGracefulShutdown()
        await running.first?.value
    }

    private static var options: CallOptions {
        var options = CallOptions.defaults
        options.timeout = callTimeout
        return options
    }

    private func registerAll() async {
        let registry = Tributaries_V1_RegistryService.Client(wrapping: client)
        var pending = infos[...]
        var delay = retryFirst
        var reported = false
        while let info = pending.first, !Task.isCancelled {
            var request = Tributaries_V1_RegisterFactoryRequest()
            request.info = info
            request.factoryEndpoint = factoryEndpoint
            do {
                let response = try await registry.registerFactory(request, options: Self.options)
                factoryIDs.withLock { $0.append((info.name, response.factoryID)) }
                logger.info("Registered \(info.name)")
                pending = pending.dropFirst()
                delay = retryFirst
                reported = false
            } catch let error as RPCError where error.code == .invalidArgument {
                logger.error("Registry rejected \(info.name): \(error.message)")
                pending = pending.dropFirst()
            } catch {
                if !reported {
                    logger.warning("Can't reach the registry at \(self.registry) (\(describe(error))); retrying")
                    reported = true
                }
                try? await Task.sleep(for: delay)
                delay = min(delay * 2, retryMax)
            }
        }
    }
}
