// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "SimBridge",
    defaultLocalization: "fa",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "SimBridge",
            targets: ["SimBridge"]
        ),
        .library(
            name: "SimBridgeWidget",
            targets: ["SimBridgeWidget"]
        )
    ],
    targets: [
        .target(
            name: "SimBridgeShared",
            path: "SimBridgeShared"
        ),
        .target(
            name: "SimBridge",
            dependencies: ["SimBridgeShared"],
            path: "SimBridge",
            exclude: [
                "Info.plist",
                "Assets.xcassets"
            ]
        ),
        .target(
            name: "SimBridgeWidget",
            dependencies: ["SimBridgeShared"],
            path: "SimBridgeWidget"
        ),
        .testTarget(
            name: "SimBridgeTests",
            dependencies: ["SimBridge", "SimBridgeShared"],
            path: "SimBridgeTests"
        )
    ]
)
