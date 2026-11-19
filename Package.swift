// swift-tools-version:5.5
import PackageDescription

let package = Package(
    name: "RouteSwitch",
    platforms: [
        .macOS(.v12)
    ],
    targets: [
        .executableTarget(
            name: "RouteSwitch",
            path: "Sources/RouteSwitch"
        )
    ]
)
