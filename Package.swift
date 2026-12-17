// swift-tools-version:6.0
import PackageDescription

let package = Package(
    name: "tributaries-swift-kit",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "TributariesKit", targets: ["TributariesKit"]),
        .library(name: "TributariesUI", targets: ["TributariesUI"]),
    ],
    dependencies: [
        .package(url: "https://github.com/grpc/grpc-swift-2.git", from: "2.4.0"),
        .package(url: "https://github.com/grpc/grpc-swift-nio-transport.git", from: "2.13.0"),
        .package(url: "https://github.com/apple/swift-log.git", from: "1.6.0"),
        // The generated protocol code, from the Buf Schema Registry's Swift registry.
        // .swiftpm/configuration/registries.json points the "buf" scope there.
        .package(
            id: "buf.nklein_tributaries-proto_grpc_swift-protobuf",
            exact: "2.5.0-20261211223134-5cd4ed1fd65f.1"
        ),
    ],
    targets: [
        // Everything gRPC and protobuf: serving FactoryService, InstanceService, and
        // StreamService, registering, and subscribing to upstreams. Components see
        // plain types.
        .target(
            name: "TributariesKit",
            dependencies: [
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(name: "Logging", package: "swift-log"),
                .product(
                    name: "Nklein_TributariesProto_Grpc_SwiftProtobuf",
                    package: "buf.nklein_tributaries-proto_grpc_swift-protobuf"
                ),
            ]
        ),
        // What every visualizer shares: ID colors, the unit square, pan/zoom/rotate,
        // and surfaces (a window, a tab, or an overlay). SwiftUI only, in its API.
        .target(name: "TributariesUI"),
        .testTarget(name: "TributariesUITests", dependencies: ["TributariesUI"]),
        .testTarget(
            name: "TributariesKitTests",
            dependencies: [
                "TributariesKit",
                .product(name: "GRPCCore", package: "grpc-swift-2"),
                .product(name: "GRPCNIOTransportHTTP2", package: "grpc-swift-nio-transport"),
                .product(
                    name: "Nklein_TributariesProto_Grpc_SwiftProtobuf",
                    package: "buf.nklein_tributaries-proto_grpc_swift-protobuf"
                ),
            ]
        ),
    ]
)
