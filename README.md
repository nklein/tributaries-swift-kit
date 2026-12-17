# tributaries-swift-kit

`TributariesKit`, a Swift package for writing
[Tributaries](https://github.com/nklein/tributaries-proto) components. It serves the
protocol over gRPC (FactoryService, InstanceService, and StreamService), registers
with the control plane, and subscribes to upstreams. A component works only with plain Swift types:
`Snapshot`s of entries keyed by ID, and configurations as JSON values checked against
the component's JSON Schema.

It serves sinks (an input, no output) and models (an output, stepped on a clock,
with or without an input). Used by
[tributaries-metronome-av](https://github.com/nklein/tributaries-metronome-av).

## Using it

```swift
.package(url: "https://github.com/nklein/tributaries-swift-kit.git", branch: "develop"),
...
.product(name: "TributariesKit", package: "tributaries-swift-kit"),
```

Copy `.swiftpm/configuration/registries.json` into your package too. It tells SwiftPM
where to find the generated protocol code: packages whose names start with `buf.` come
from the Buf Schema Registry. SwiftPM warns that the Buf archives are "not signed".
That's expected, because the BSR doesn't sign them.

```swift
import TributariesKit

final class MySink: Sink { ... }

let spec = FactorySpec(
    name: "my-sink", description: "...", input: PortSpec(.single, 2),
    configSchema: schema, make: { id in MySink(id) }
)
// A model: `advance` runs rate_hz times a second while running, given the latest
// frame from each upstream, and returns the entries of the next output frame.
final class MyModel: Model {
    func advance(now: Double, inputs: [Snapshot?]) -> [EntryKey: [Double]]? { ... }
    ...
}

let modelSpec = FactorySpec(
    name: "my-model", description: "...", input: PortSpec(.single, 6), output: PortSpec(.single, 1),
    configSchema: schema, makeModel: { id in MyModel(id) }
)

let host = try ComponentHost(specs: [spec, modelSpec], registry: "localhost:5700")
try await host.start()
...
await host.stop()   // unregisters, then exits every instance
```

The default `advertiseHost`, `localhost`, works only when the control plane runs on
the same machine. Otherwise pass `advertiseHost: primaryLANAddress() ?? "localhost"`,
which picks this device's IPv4 address on Ethernet or Wi-Fi.

## Testing

```sh
swift test
```

The tests run the protocol over loopback gRPC against a fake control plane and a fake
upstream.
