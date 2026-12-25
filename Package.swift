// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "HyperionSwift",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(name: "HyperionCore", targets: ["HyperionCore"]),
        .executable(name: "HyperionSwift", targets: ["HyperionSwift"])
    ],
    targets: [
        .target(
            name: "HyperionCore",
            dependencies: [],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("ScreenCaptureKit"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("Accelerate"),
                .linkedFramework("Network"),
                .linkedFramework("ServiceManagement"),
                .linkedFramework("AppKit")
            ]
        ),
        .executableTarget(
            name: "HyperionSwift",
            dependencies: ["HyperionCore"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ],
            linkerSettings: [
                .linkedFramework("SwiftUI"),
                .linkedFramework("AppKit")
            ]
        ),
        .testTarget(
            name: "HyperionCoreTests",
            dependencies: ["HyperionCore"],
            swiftSettings: [
                .swiftLanguageMode(.v5)
            ]
        )
    ]
)
