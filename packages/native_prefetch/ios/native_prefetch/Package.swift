// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "native_prefetch",
    platforms: [
        .iOS("15.0")
    ],
    products: [
        .library(name: "native-prefetch", targets: ["native_prefetch"])
    ],
    dependencies: [
        .package(name: "FlutterFramework", path: "../FlutterFramework"),
        .package(name: "NativePrefetchCore", path: "../../../../native/NativePrefetchCore")
    ],
    targets: [
        .target(
            name: "native_prefetch",
            dependencies: [
                .product(name: "FlutterFramework", package: "FlutterFramework"),
                .product(name: "NativePrefetchCore", package: "NativePrefetchCore")
            ],
            resources: [
                // If your plugin requires a privacy manifest, for example if it uses any required
                // reason APIs, update the PrivacyInfo.xcprivacy file to describe your plugin's
                // privacy impact, and then uncomment these lines.
                // .process("PrivacyInfo.xcprivacy"),
            ]
        )
    ]
)
