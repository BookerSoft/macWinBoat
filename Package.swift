// swift-tools-version: 6.0
import Foundation
import PackageDescription

// DockBridge runs inside FreeRDP, so it is built against the FreeRDP it will
// run with: Homebrew's, or for the self-contained app the copy that
// scripts/build-app.sh downloads (MWB_DEPS names that folder).
let deps = ProcessInfo.processInfo.environment["MWB_DEPS"] ?? "/opt/homebrew"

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
        .target(name: "DockBridge",
                cSettings: [.unsafeFlags(["-fobjc-arc", "-fno-modules", "-I\(deps)/opt/sdl3/include",
                                          "-I\(deps)/opt/freerdp/include/freerdp3", "-I\(deps)/opt/freerdp/include/winpr3"])],
                linkerSettings: [.unsafeFlags(["-L\(deps)/opt/sdl3/lib", "-L\(deps)/opt/freerdp/lib"]), .linkedFramework("AppKit"),
                                 .linkedLibrary("SDL3"), .linkedLibrary("freerdp3"), .linkedLibrary("winpr3")]),
        .executableTarget(name: "macwinboat", dependencies: ["MacWinBoatCore"]),
        .testTarget(name: "MacWinBoatCoreTests", dependencies: ["MacWinBoatCore"]),
    ]
)
