// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "ClearDictationKit",
    platforms: [
        .iOS(.v26),
        .macOS(.v15),
    ],
    products: [
        .library(
            name: "ClearDictationKit",
            targets: ["ClearDictationKit"]
        ),
    ],
    targets: [
        .target(
            name: "ClearDictationKit",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .testTarget(
            name: "ClearDictationKitTests",
            dependencies: ["ClearDictationKit"],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
