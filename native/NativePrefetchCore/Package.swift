// swift-tools-version: 5.9
// Standalone pure Swift package for native_prefetch.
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
            dependencies: []
        ),
        .testTarget(
            name: "NativePrefetchCoreTests",
            dependencies: ["NativePrefetchCore"]
        )
    ]
)
