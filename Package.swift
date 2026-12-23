// swift-tools-version: 6.2
import PackageDescription

// Build the app with Xcode. This package runs the core tests without launching it.
let package = Package(
    name: "LosslessSwitcher",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "SwitcherCore",
            path: "LosslessSwitcher",
            exclude: [
                "Assets.xcassets", "LosslessSwitcher.entitlements", "ContentView.swift",
                "LosslessSwitcherApp.swift"
            ],
            swiftSettings: [.defaultIsolation(MainActor.self)]
        ),
        .testTarget(name: "SwitcherCoreTests", dependencies: ["SwitcherCore"])
    ],
    swiftLanguageModes: [.v5]
)
