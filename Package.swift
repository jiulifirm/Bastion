// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Bastion",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "BastionProtocol", targets: ["BastionProtocol"]),
        .library(name: "BastionCore", targets: ["BastionCore"]),
        .library(name: "BastionClients", targets: ["BastionClients"]),
        .executable(name: "Bastion", targets: ["BastionApp"]),
    ],
    targets: [
        .target(name: "BastionProtocol"),
        .target(name: "BastionCore", dependencies: ["BastionProtocol"]),
        .target(name: "BastionClients", dependencies: ["BastionCore"]),
        .executableTarget(name: "BastionApp", dependencies: ["BastionProtocol", "BastionCore", "BastionClients"]),
        .testTarget(name: "BastionClientsTests", dependencies: ["BastionClients"], resources: [.copy("Fixtures/migration-public.json")]),
        .testTarget(name: "BastionCoreTests", dependencies: ["BastionCore"], resources: [.copy("Fixtures/portal-public.pem")]),
        .testTarget(
            name: "BastionProtocolTests",
            dependencies: ["BastionProtocol"],
            resources: [.copy("Fixtures/vendor-fixtures.json")]
        ),
    ]
)
