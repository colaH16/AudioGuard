// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "AudioGuard",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "AudioGuard", targets: ["AudioGuard"]),
        .executable(name: "GuardProbe", targets: ["GuardProbe"]),
        .executable(name: "GuardInstaller", targets: ["GuardInstaller"]),
        .executable(name: "GuardService", targets: ["GuardService"])
    ],
    targets: [
        .target(name: "GuardCore"),
        .executableTarget(name: "AudioGuard", dependencies: ["GuardCore"]),
        .executableTarget(name: "GuardInstaller", dependencies: ["GuardCore"]),
        .executableTarget(name: "GuardService", dependencies: ["GuardCore"]),
        .executableTarget(name: "GuardProbe"),
        .testTarget(name: "GuardCoreTests", dependencies: ["GuardCore"])
    ]
)
