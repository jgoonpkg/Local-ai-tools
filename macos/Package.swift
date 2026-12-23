// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "LocalAI",
    platforms: [.macOS(.v26)],
    products: [
        .executable(name: "LocalAI", targets: ["LocalAI"])
    ],
    targets: [
        .executableTarget(
            name: "LocalAI",
            path: "Sources"
        )
    ],
    swiftLanguageModes: [.v5]
)
