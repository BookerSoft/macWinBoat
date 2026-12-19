// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "macWinBoat",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "macwinboat", targets: ["macwinboat"]),
        .library(name: "MacWinBoatCore", targets: ["MacWinBoatCore"]),
        .library(name: "DockBridge", type: .dynamic, targets: ["DockBridge"]),
    ],
    targets: [
        .target(name: "MacWinBoatCore"),
        // Runs inside FreeRDP, so it is built against Homebrew's copy.
        .target(name: "DockBridge",
                cSettings: [.unsafeFlags(["-fobjc-arc", "-fno-modules", "-I/opt/homebrew/include", "-I/opt/homebrew/include/freerdp3",
                                          "-I/opt/homebrew/include/winpr3"])],
                linkerSettings: [.unsafeFlags(["-L/opt/homebrew/lib"]), .linkedFramework("AppKit"),
                                 .linkedLibrary("SDL3"), .linkedLibrary("freerdp3"), .linkedLibrary("winpr3")]),
        .executableTarget(name: "macwinboat", dependencies: ["MacWinBoatCore"]),
        .testTarget(name: "MacWinBoatCoreTests", dependencies: ["MacWinBoatCore"]),
    ]
)
