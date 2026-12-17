// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "SpaceLaunch",
    platforms: [.macOS(.v26)],
    targets: [
        .executableTarget(
            name: "SpaceLaunch",
            path: "Sources/SpaceLaunch",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Speech"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("Carbon"),
                .linkedFramework("FoundationModels"),
            ]
        ),
    ]
)
