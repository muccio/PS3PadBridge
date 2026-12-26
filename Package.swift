// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "PS3PadBridge",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "PS3PadBridge", targets: ["PS3PadBridge"])
    ],
    targets: [
        .executableTarget(
            name: "PS3PadBridge",
            path: "Sources/PS3PadBridge",
            linkerSettings: [
                .linkedFramework("IOKit"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("AppKit"),
                .linkedFramework("ApplicationServices"),
                .linkedFramework("UniformTypeIdentifiers")
            ]
        )
    ]
)
