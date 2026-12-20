// swift-tools-version: 6.4

import PackageDescription

let package = Package(
    name: "ClearDictationKit",
    platforms: [
        .iOS(.v27),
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
            resources: [
                .copy("Resources/cmudict.bin"),
            ],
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
