// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "WallyVoice",
    platforms: [
        .macOS("14.2")
    ],
    products: [
        .executable(name: "WallyVoice", targets: ["WallyVoice"])
    ],
    targets: [
        .executableTarget(
            name: "WallyVoice",
            path: "Sources/WallyVoice",
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreMedia")
            ]
        )
    ]
)
