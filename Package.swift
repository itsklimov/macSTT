// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "itsSTT",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(url: "https://github.com/apple/swift-log.git", from: "1.18.0"),
        .package(url: "https://github.com/FluidInference/FluidAudio.git", from: "0.18.8", traits: []),
        .package(url: "https://github.com/sparkle-project/Sparkle.git", from: "2.11.2"),
    ],
    targets: [
        .executableTarget(
            name: "itsSTT",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
                .product(name: "FluidAudio", package: "FluidAudio"),
                .product(name: "Sparkle", package: "Sparkle"),
            ],
            path: "Sources/itsSTT",
            exclude: [
                "AppIcon.icon",
                "Assets.xcassets",
            ]
        ),
        .testTarget(
            name: "itsSTTTests",
            dependencies: ["itsSTT"],
            path: "Tests"
        ),
    ]
)
