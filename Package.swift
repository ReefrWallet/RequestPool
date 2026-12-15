// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "RequestPool",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "RequestPool", targets: ["RequestPool"]),
        .library(name: "RequestPoolTestServer", targets: ["RequestPoolTestServer"])
    ],
    targets: [
        .target(name: "RequestPool"),
        // Virtual-time workloads shared by the tests and the benchmark; not a product.
        .target(name: "RequestPoolSimulation", dependencies: ["RequestPool"]),
        .executableTarget(name: "SchedulerBenchmark", dependencies: ["RequestPoolSimulation"]),
        // A loopback server that enforces limits and logs what arrives. For tests here and in client packages.
        .target(name: "RequestPoolTestServer", dependencies: ["RequestPool"]),
        .testTarget(
            name: "RequestPoolTests",
            dependencies: ["RequestPool", "RequestPoolSimulation", "RequestPoolTestServer"]
        )
    ],
    swiftLanguageModes: [.v6]
)
