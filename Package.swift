// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "mt-tray",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "mt-tray",
            path: "Sources/mt-tray"
        )
    ]
)