// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "CFSwitcher",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "CFSwitcherCore", targets: ["CFSwitcherCore"]),
        .executable(name: "CFSwitcher", targets: ["CFSwitcher"])
    ],
    targets: [
        .target(name: "CFSwitcherCore"),
        .executableTarget(
            name: "CFSwitcher",
            dependencies: ["CFSwitcherCore"]
        ),
        .testTarget(
            name: "CFSwitcherCoreTests",
            dependencies: ["CFSwitcherCore"]
        )
    ]
)
