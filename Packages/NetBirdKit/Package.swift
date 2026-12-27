// swift-tools-version: 6.2
import PackageDescription

// The same as the app target, so async code behaves alike on both sides.
let settings: [SwiftSetting] = [
    .enableUpcomingFeature("NonisolatedNonsendingByDefault"),
    .enableUpcomingFeature("InferIsolatedConformances"),
]

let package = Package(
    name: "NetBirdKit",
    // macOS is here so the tests run on the Mac without a simulator.
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "NetBirdKit", targets: ["NetBirdKit"]),
    ],
    targets: [
        .target(name: "NetBirdKit", swiftSettings: settings),
        .testTarget(
            name: "NetBirdKitTests",
            dependencies: ["NetBirdKit"],
            resources: [.copy("Fixtures")],
            swiftSettings: settings
        ),
    ]
)
