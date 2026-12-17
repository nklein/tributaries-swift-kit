/// What every component does. The plumbing calls these; the component never sees
/// gRPC or protobuf. A component implements `Sink` or `Model`, which add to this.
///
/// Calls can come from any thread, so implementations must be thread-safe, and
/// each must return promptly: signal whatever does the work rather than doing it.
public protocol Component: AnyObject, Sendable {
    /// Replaces the configuration. It has already been checked against the
    /// factory's schema, with defaults filled in. Throw `ConfigError` to reject
    /// it for reasons the schema can't express, changing nothing.
    func configure(_ config: [String: JSONValue]) throws

    /// Clears internal state without changing the run state.
    func reset()

    /// The instance was started or paused.
    func runStateChanged(_ state: RunState)

    /// The instance is exiting: free everything. Called once, after the Exit
    /// response has gone out, and after the last call to `receive` or `advance`.
    func exit() async
}

/// A component with an input and no output, such as a display.
public protocol Sink: Component {
    /// The latest input frame from the upstream. Frames keep arriving while
    /// paused, so that work resumes on fresh data.
    func receive(_ snapshot: Snapshot)
}

/// A component with an output, stepped on a clock: a model, or a source when it
/// has no input. The plumbing keeps only the latest frame from each upstream and
/// hands them to `advance`.
public protocol Model: Component {
    /// Computes one step while running, `rate_hz` times a second (from the
    /// configuration; 30 if it has none). `now` is in seconds since 1970.
    /// `inputs` holds the latest frame from each upstream, in Connect order, or
    /// nil for an upstream that hasn't sent one yet. Return every entry that
    /// exists now, or nil to emit nothing this step.
    func advance(now: Double, inputs: [Snapshot?]) -> [EntryKey: [Double]]?
}

/// The component an instance runs, of whichever kind.
public enum Behavior: Sendable {
    case sink(any Sink)
    case model(any Model)

    public var component: any Component {
        switch self {
        case let .sink(sink): sink
        case let .model(model): model
        }
    }
}

/// One factory: what it makes, and how.
public struct FactorySpec: Sendable {
    public var name: String
    public var description: String
    /// Most instances at once; nil for unbounded.
    public var maxInstances: Int?
    /// Nil for a source.
    public var input: PortSpec?
    /// Nil for a sink.
    public var output: PortSpec?
    /// How many upstreams an instance takes. Nil means the protocol's default:
    /// one if there is an input, none otherwise.
    public var upstreams: Bounds?
    /// JSON Schema for the configuration.
    public var configSchema: JSONValue?
    /// Makes the component for a new instance, given its ID.
    public var make: @Sendable (_ instanceID: String) async -> Behavior

    /// A sink factory.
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
        self.output = nil
        self.upstreams = upstreams
        self.configSchema = configSchema
        self.make = { id in .sink(await make(id)) }
    }

    /// A model factory, or a source factory when `input` is nil.
    public init(
        name: String,
        description: String,
        maxInstances: Int? = nil,
        input: PortSpec?,
        output: PortSpec,
        upstreams: Bounds? = nil,
        configSchema: JSONValue? = nil,
        makeModel: @escaping @Sendable (_ instanceID: String) async -> any Model
    ) {
        self.name = name
        self.description = description
        self.maxInstances = maxInstances
        self.input = input
        self.output = output
        self.upstreams = upstreams
        self.configSchema = configSchema
        self.make = { id in .model(await makeModel(id)) }
    }

    var upstreamBounds: Bounds { upstreams ?? .exactly(input == nil ? 0 : 1) }
}
