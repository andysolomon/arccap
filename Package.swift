// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "ArcCap",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "ArcCap",
            path: "Sources/ArcCap"
        )
    ]
)
