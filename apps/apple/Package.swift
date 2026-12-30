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
            name: "AmirrorCoreFFI",
            dependencies: ["CAmirrorCore"],
            path: "Sources/AmirrorCoreFFI",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
        .executableTarget(
            name: "AmirrorMac",
            dependencies: ["AmirrorCoreFFI", "CAmirrorCore"],
            path: ".",
            exclude: [
                "Package.swift",
                "Resources",
                "Sources/CAmirrorCore",
                "Sources/AmirrorCoreFFI",
                "Tests",
            ],
            sources: [
                "Sources/AmirrorMac",
                "Generated/SpinaDefaults.generated.swift",
                "Generated/SpinaKernelBridge.generated.swift",
                "Generated/SpinaTokens.generated.swift",
            ],
            resources: [
                .copy("Generated/Localizable.xcstrings"),
            ],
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
            dependencies: ["AmirrorMac", "AmirrorCoreFFI", "CAmirrorCore"],
            path: "Tests/AmirrorTests",
            swiftSettings: [
                .swiftLanguageMode(.v6),
            ]
        ),
    ]
)
