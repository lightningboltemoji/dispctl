// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "dispctl",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "dispctl", targets: ["dispctl"]),
    ],
    targets: [
        .target(
            name: "DispctlCore",
            linkerSettings: [
                .linkedFramework("CoreGraphics"),
                .linkedFramework("IOKit"),
            ]
        ),
        .executableTarget(name: "dispctl", dependencies: ["DispctlCore"]),
        .testTarget(name: "DispctlCoreTests", dependencies: ["DispctlCore"]),
    ]
)
