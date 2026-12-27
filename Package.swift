// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "OpenLoupeCore",
    platforms: [
        .macOS(.v14),
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "OpenLoupeCore",
            targets: ["OpenLoupeCore"]
        )
    ],
    targets: [
        .target(
            name: "OpenLoupeCore",
            path: "Sources/OpenLoupeCore",
            linkerSettings: [
                .linkedLibrary("z")
            ]
        ),
        .testTarget(
            name: "OpenLoupeCoreTests",
            dependencies: ["OpenLoupeCore"],
            path: "Tests/OpenLoupeCoreTests"
        )
    ]
)
