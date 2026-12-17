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

## TributariesUI

A second library, for visualizers on macOS and iPadOS. Its API is SwiftUI only.

```swift
.product(name: "TributariesUI", package: "tributaries-swift-kit"),
```

- **`IDColor`**: an ID's color, the same in every component: `IDColor.color(for: "d1")`
  is `#f28f55`. `IDColor.rgb(for:)` gives the components, for a shader.
- **`UnitSquare`**: the base components' mapping between positions and pixels. The
  origin is at the top left, y goes down, and the view's longer side spans 0 to 1.
- **`ViewTransform`**: a pan, zoom, and rotation, with `apply`, `invert`, and `affine`
  for drawing. `.viewTransformGestures($transform)` drives one from drag and two-finger
  trackpad scroll (pan), pinch and the mouse wheel (zoom), a two-finger twist
  (rotate), and double-click or double-tap to reset.
- **Surfaces**: a component shows its view as a `Surface`, either `.content` or
  `.overlay`, through a `SurfaceHost`. `WindowSurfaceHost` (macOS) gives each its own
  window, as a standalone app does; the shared app shows them as tabs.

```swift
func makeMySpec(surfaces: any SurfaceHost) -> FactorySpec {
    FactorySpec(name: "my-sink", description: "...", input: PortSpec(.single, 2)) { id in
        await MySink.make(id: id, surfaces: surfaces)   // calls surfaces.show(Surface(id: id) { MyView(...) })
    }
}
```

## Testing

```sh
swift test
```

The tests run the protocol over loopback gRPC against a fake control plane and a fake
upstream.
