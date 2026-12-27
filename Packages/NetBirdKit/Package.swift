// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "NetBirdKit",
    // macOS is here so the tests run on the Mac without a simulator.
    platforms: [.iOS(.v26), .macOS(.v26)],
    products: [
        .library(name: "NetBirdKit", targets: ["NetBirdKit"]),
    ],
    targets: [
        .target(name: "NetBirdKit"),
        .testTarget(
            name: "NetBirdKitTests",
            dependencies: ["NetBirdKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
