// swift-tools-version:6.0
// One-off check against the real API.
import PackageDescription

let package = Package(
    name: "Live",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(name: "ipwho-integration-vapor", path: ".."),
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
    ],
    targets: [
        .executableTarget(
            name: "Live",
            dependencies: [
                .product(name: "IPWhoVapor", package: "ipwho-integration-vapor"),
                .product(name: "Vapor", package: "vapor"),
            ]
        )
    ]
)
