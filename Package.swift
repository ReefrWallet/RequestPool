// swift-tools-version: 6.0

import PackageDescription

let package = Package(
    name: "RequestPool",
    platforms: [
        .iOS(.v18),
        .macOS(.v15)
    ],
    products: [
        .library(name: "RequestPool", targets: ["RequestPool"])
    ],
    targets: [
        .target(name: "RequestPool"),
        // Virtual-time workloads shared by the tests and the benchmark; not a product.
        .target(name: "RequestPoolSimulation", dependencies: ["RequestPool"]),
        .executableTarget(name: "SchedulerBenchmark", dependencies: ["RequestPoolSimulation"]),
        .testTarget(name: "RequestPoolTests", dependencies: ["RequestPool", "RequestPoolSimulation"])
    ],
    swiftLanguageModes: [.v6]
)
