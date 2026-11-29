// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "LocalAI",
    platforms: [.macOS(.v13)],
    products: [
        .executable(name: "LocalAI", targets: ["LocalAI"])
    ],
    targets: [
        .executableTarget(
            name: "LocalAI",
            path: "Sources"
        )
    ]
)
