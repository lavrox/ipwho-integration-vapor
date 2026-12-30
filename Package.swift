// swift-tools-version:6.0
import PackageDescription

// IPWho.org IP geolocation for Vapor (https://www.ipwho.org).
// Keywords: lavrox, ipwho, geoip, ip-geolocation. By Lavrox, MIT licence.
let package = Package(
    name: "IPWhoVapor",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "IPWhoVapor", targets: ["IPWhoVapor"])
    ],
    dependencies: [
        .package(url: "https://github.com/vapor/vapor.git", from: "4.122.0"),
        // Both are dependencies of Vapor already.
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.24.0"),
        .package(url: "https://github.com/apple/swift-nio.git", from: "2.81.0"),
    ],
    targets: [
        .target(
            name: "IPWhoVapor",
            dependencies: [
                .product(name: "Vapor", package: "vapor"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ]
        ),
        .testTarget(
            name: "IPWhoVaporTests",
            dependencies: [
                "IPWhoVapor",
                .product(name: "Vapor", package: "vapor"),
                .product(name: "VaporTesting", package: "vapor"),
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "NIOCore", package: "swift-nio"),
                .product(name: "NIOHTTP1", package: "swift-nio"),
                .product(name: "NIOConcurrencyHelpers", package: "swift-nio"),
            ],
            resources: [.copy("reply-91.0.0.1.json")]
        ),
    ]
)
