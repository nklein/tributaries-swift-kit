/// What a sink component does with its input. The plumbing calls these; the
/// component never sees gRPC or protobuf.
///
/// Calls can come from any thread, so implementations must be thread-safe, and
/// each must return promptly: signal whatever does the work rather than doing it.
public protocol Sink: AnyObject, Sendable {
    /// Replaces the configuration. It has already been checked against the
    /// factory's schema, with defaults filled in. Throw `ConfigError` to reject
    /// it for reasons the schema can't express, changing nothing.
    func configure(_ config: [String: JSONValue]) throws

    /// Clears internal state without changing the run state.
    func reset()

    /// The latest input frame from the upstream. Frames keep arriving while
    /// paused, so that work resumes on fresh data.
    func receive(_ snapshot: Snapshot)

    /// The instance was started or paused.
    func runStateChanged(_ state: RunState)

    /// The instance is exiting: free everything. Called once, after the Exit
    /// response has gone out.
    func exit() async
}

/// One factory: what it makes, and how.
///
/// Only sinks are supported so far: there is no StreamService, so there is no
/// output port.
public struct FactorySpec: Sendable {
    public var name: String
    public var description: String
    /// Most instances at once; nil for unbounded.
    public var maxInstances: Int?
    public var input: PortSpec
    /// How many upstreams an instance takes. Nil means the protocol's default, one.
    public var upstreams: Bounds?
    /// JSON Schema for the configuration.
    public var configSchema: JSONValue?
    /// Makes the sink for a new instance, given its ID.
    public var make: @Sendable (_ instanceID: String) async -> any Sink

    public init(
        name: String,
        description: String,
        maxInstances: Int? = nil,
        input: PortSpec,
        upstreams: Bounds? = nil,
        configSchema: JSONValue? = nil,
        make: @escaping @Sendable (_ instanceID: String) async -> any Sink
    ) {
        self.name = name
        self.description = description
        self.maxInstances = maxInstances
        self.input = input
        self.upstreams = upstreams
        self.configSchema = configSchema
        self.make = make
    }

    var upstreamBounds: Bounds { upstreams ?? .exactly(1) }
}
