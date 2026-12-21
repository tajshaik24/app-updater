// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "app-updater",
    platforms: [.macOS(.v13)],
    products: [
        .library(name: "AppUpdater", targets: ["AppUpdater"]),
    ],
    targets: [
        .target(name: "AppUpdater"),
        .testTarget(name: "AppUpdaterTests", dependencies: ["AppUpdater"]),
    ]
)
