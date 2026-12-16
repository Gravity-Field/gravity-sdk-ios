// swift-tools-version: 5.9
// The swift-tools-version declares the minimum version of Swift required to build this package.

import PackageDescription

let package = Package(
    name: "GravitySDK",
    defaultLocalization: "en",
    platforms: [
    	.iOS(.v14)
    ],
    products: [
        // Products define the executables and libraries a package produces, making them visible to other packages.
        .library(
            name: "GravitySDK",
            targets: ["GravitySDK"])
    ],
    targets: [
        // Targets are the basic building blocks of a package, defining a module or a test suite.
        // Targets can depend on other targets in this package and products from dependencies.
        .target(
            name: "GravitySDK", resources: [.process("Resources")]),
        .target(name: "NetworkTestGuard", path: "Tests/NetworkTestGuard", publicHeadersPath: "include"),
        .testTarget(
            name: "GravitySDKTests",
            dependencies: ["GravitySDK", "NetworkTestGuard"],
            resources: [.process("Fixtures")]
        )
    ]
)
