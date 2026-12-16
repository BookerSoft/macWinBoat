// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "macWinBoat",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "macwinboat", targets: ["macwinboat"]),
        .library(name: "MacWinBoatCore", targets: ["MacWinBoatCore"]),
    ],
    targets: [
        .target(name: "MacWinBoatCore"),
        .executableTarget(name: "macwinboat", dependencies: ["MacWinBoatCore"]),
        .testTarget(name: "MacWinBoatCoreTests", dependencies: ["MacWinBoatCore"]),
    ]
)
