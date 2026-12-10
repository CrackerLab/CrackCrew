// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GlassCrew",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .executable(name: "GlassCrew", targets: ["GlassCrew"])
    ],
    targets: [
        .executableTarget(
            name: "GlassCrew",
            path: "Sources/GlassCrew",
            swiftSettings: [
                .swiftLanguageMode(.v6)
            ],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("CFNetwork"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("Accelerate"),
                .linkedLibrary("sqlite3")
            ]
        )
    ]
)
