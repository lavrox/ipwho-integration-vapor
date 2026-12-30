// swift-tools-version:6.0
// A separate package that uses IPWhoVapor the way an application does.
// From the repository root: swift run --package-path example
import PackageDescription

let package = Package(
    name: "Example",
    platforms: [.macOS(.v13)],
    dependencies: [
        .package(name: "ipwho-integration-vapor", path: ".."),
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
    ],
    targets: [
        .executableTarget(
            name: "Example",
            dependencies: [
                .product(name: "IPWhoVapor", package: "ipwho-integration-vapor"),
                .product(name: "Vapor", package: "vapor"),
            ]
        )
    ]
)
