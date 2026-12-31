// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "AmirrorMac",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .library(name: "AmirrorCoreFFI", targets: ["AmirrorCoreFFI"]),
        .executable(name: "AmirrorMac", targets: ["AmirrorMac"]),
    ],
    targets: [
        .target(
            name: "CAmirrorCore",
            path: "Sources/CAmirrorCore",
            publicHeadersPath: "include"
        ),
        .target(
            name: "SpinaGenerated",
            path: "Generated",
            sources: [
                "SpinaDefaults.generated.swift",
                "SpinaKernelBridge.generated.swift",
                "SpinaTokens.generated.swift",
            ],
            resources: [
                .copy("Localizable.xcstrings"),
            ],
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .target(
            name: "AmirrorCoreFFI",
            dependencies: ["CAmirrorCore", "SpinaGenerated"],
            path: "Sources/AmirrorCoreFFI",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "AmirrorMac",
            dependencies: ["AmirrorCoreFFI", "CAmirrorCore", "SpinaGenerated"],
            path: "Sources/AmirrorMac",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreImage"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("Metal"),
                .linkedFramework("MetalKit"),
                .linkedFramework("UniformTypeIdentifiers"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("VideoToolbox"),
                .linkedFramework("SwiftUI"),
            ]
        ),
        .testTarget(
            name: "AmirrorTests",
            dependencies: ["AmirrorMac", "AmirrorCoreFFI", "CAmirrorCore", "SpinaGenerated"],
            path: "Tests/AmirrorTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
