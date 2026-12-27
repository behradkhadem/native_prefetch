// swift-tools-version: 5.9
// Root SwiftPM manifest for NativePrefetchCore.
// INVARIANT: MUST NEVER depend on Flutter.framework so NotificationServiceExtension
// targets stay well below Apple's 24 MB Jetsam memory limit.

import PackageDescription

let package = Package(
    name: "NativePrefetchCore",
    platforms: [
        .iOS(.v15),
        .macOS(.v12)
    ],
    products: [
        .library(
            name: "NativePrefetchCore",
            targets: ["NativePrefetchCore"]
        )
    ],
    targets: [
        .target(
            name: "NativePrefetchCore",
            dependencies: [],
            path: "native/NativePrefetchCore/Sources/NativePrefetchCore"
        ),
        .testTarget(
            name: "NativePrefetchCoreTests",
            dependencies: ["NativePrefetchCore"],
            path: "native/NativePrefetchCore/Tests/NativePrefetchCoreTests"
        )
    ]
)
