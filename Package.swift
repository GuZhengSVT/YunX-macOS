// swift-tools-version: 6.0
// YunX-macOS - Native macOS port of YunX (AGPL-3.0)

import PackageDescription

let package = Package(
    name: "YunXMacOS",
    defaultLocalization: "zh-Hans",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "YunXCore", targets: ["YunXCore"]),
        .library(name: "YunXEngine", targets: ["YunXEngine"]),
        .library(name: "YunXPlatforms", targets: ["YunXPlatforms"]),
        .executable(name: "YunXApp", targets: ["YunXApp"])
    ],
    targets: [
        .target(
            name: "YunXCore",
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedLibrary("z")
            ]
        ),
        .target(
            name: "YunXEngine",
            dependencies: ["YunXCore"]
        ),
        .target(
            name: "YunXPlatforms",
            dependencies: ["YunXCore", "YunXEngine"]
        ),
        .executableTarget(
            name: "YunXApp",
            dependencies: ["YunXCore", "YunXEngine", "YunXPlatforms"],
            resources: [.process("Resources/PlatformLogos")]
        ),
        .testTarget(
            name: "YunXTests",
            dependencies: ["YunXCore", "YunXEngine", "YunXPlatforms", "YunXApp"]
        )
    ]
)
