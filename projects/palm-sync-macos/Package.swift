// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "PalmSyncMac",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "PalmSyncMac", targets: ["PalmSyncMac"]),
        .executable(name: "palm-probe", targets: ["PalmProbe"])
    ],
    targets: [
        .systemLibrary(
            name: "CSQLite"
        ),
        .target(
            name: "PalmSyncCore",
            dependencies: ["CSQLite"]
        ),
        .executableTarget(
            name: "PalmSyncMac",
            dependencies: ["PalmSyncCore"],
            linkerSettings: [.linkedFramework("IOBluetooth")]
        ),
        .executableTarget(
            name: "PalmProbe",
            dependencies: ["PalmSyncCore"]
        ),
        .testTarget(
            name: "PalmSyncMacTests",
            dependencies: ["PalmSyncMac"]
        ),
        .testTarget(
            name: "PalmSyncCoreTests",
            dependencies: ["PalmSyncCore", "CSQLite"]
        )
    ]
)

