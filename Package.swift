// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HeatWatch",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "HeatWatchCore", type: .static, targets: ["HeatWatchCore"]),
        .executable(name: "HeatWatch", targets: ["HeatWatch"])
    ],
    targets: [
        .target(name: "Hardware", linkerSettings: [.linkedFramework("IOKit"), .linkedFramework("CoreFoundation")]),
        .target(name: "HeatWatchCore", dependencies: ["Hardware"]),
        .executableTarget(name: "HeatWatch", dependencies: ["HeatWatchCore"])
    ]
)
