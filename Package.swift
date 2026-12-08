// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "dev-stack",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "dev-stack", targets: ["dev-stack"]),
    ],
    targets: [
        .target(
            name: "DevStackCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "dev-stack",
            dependencies: ["DevStackCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "DevStackCoreTests",
            dependencies: ["DevStackCore"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
