// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Uprise",
    defaultLocalization: "tr",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "Uprise", targets: ["Uprise"]),
        .library(name: "CoreControl", targets: ["CoreControl"]),
        .library(name: "CoreCapture", targets: ["CoreCapture"]),
        .library(name: "Presentation", targets: ["Presentation"]),
        .library(name: "AgentCore", targets: ["AgentCore"]),
        .library(name: "Backends", targets: ["Backends"])
    ],
    targets: [
        .target(
            name: "CoreControl",
            path: "Sources/CoreControl",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Carbon")
            ]
        ),
        .target(
            name: "CoreCapture",
            dependencies: ["CoreControl"],
            path: "Sources/CoreCapture",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("Accelerate"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("CoreAudio"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("ImageIO"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        ),
        .target(
            name: "Presentation",
            dependencies: ["CoreControl"],
            path: "Sources/Presentation",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CoreGraphics")
            ]
        ),
        .target(
            name: "AgentCore",
            dependencies: ["CoreControl", "CoreCapture", "Presentation"],
            path: "Sources/AgentCore",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        ),
        .target(
            name: "Backends",
            dependencies: ["CoreControl", "CoreCapture", "Presentation", "AgentCore"],
            path: "Sources/Backends",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("Security")
            ]
        ),
        .executableTarget(
            name: "Uprise",
            dependencies: [
                "CoreControl",
                "CoreCapture",
                "Presentation",
                "AgentCore",
                "Backends"
            ],
            path: "Sources/App",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("IOKit"),
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("AVFoundation"),
                .linkedFramework("ApplicationServices")
            ]
        ),
        .testTarget(
            name: "UpriseTests",
            dependencies: [
                "CoreControl",
                "CoreCapture",
                "Presentation",
                "AgentCore",
                "Backends"
            ],
            path: "Tests/UpriseTests",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ]
        )
    ]
)
