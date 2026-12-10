// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GlassCrew",
    platforms: [
        .macOS(.v15)
    ],
    products: [
        .library(name: "GlassCrewCore", targets: ["GlassCrewCore"]),
        .executable(name: "GlassCrew", targets: ["GlassCrew"])
    ],
    targets: [
        .target(
            name: "GlassCrewCore",
            path: "Sources/GlassCrewCore",
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [
                .linkedFramework("CFNetwork"),
                .linkedFramework("NaturalLanguage"),
                .linkedFramework("Accelerate"),
                .linkedLibrary("sqlite3")
            ]
        ),
        .executableTarget(
            name: "GlassCrew",
            dependencies: ["GlassCrewCore"],
            path: "Sources/GlassCrew",
            swiftSettings: [.swiftLanguageMode(.v6)],
            linkerSettings: [.linkedFramework("AppKit"), .linkedFramework("SwiftUI")]
        ),
        .testTarget(
            name: "GlassCrewTests",
            dependencies: ["GlassCrewCore"],
            path: "Tests/GlassCrewTests",
            swiftSettings: [.swiftLanguageMode(.v6)]
        )
    ]
)
