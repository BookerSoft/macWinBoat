import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Mac apps that each open one Windows app, for Spotlight, Finder and the Dock.
///
/// A launcher is a copy of this command-line tool with the Windows program in
/// its Info.plist. It hands over to a single helper app, so that macOS asks for
/// access to the VM's drive once for the helper and not once per launcher.
public struct Launchers: Sendable {
    public static let programKey = "MWBProgram"
    public static let argumentsKey = "MWBArguments"
    /// Set for apps whose windows Windows names by app id; see `WindowsApp.appID`.
    public static let appIDKey = "MWBAppID"

    /// Marks the bundle that shows the menu bar icon.
    public static let menuBarKey = "MWBMenuBar"

    /// The app that shows the menu bar icon.
    public static var menuBarApp: AppBundle {
        AppBundle(name: "macWinBoat", directory: Paths.launchersDirectory.deletingLastPathComponent(), hidden: true,
                  extraInfo: [menuBarKey: "1"], identifier: "com.macwinboat.menubar")
    }

    public let directory: URL
    public let helperDirectory: URL

    public init(directory: URL = Paths.launchersDirectory, helperDirectory: URL = Paths.appSupport) {
        self.directory = directory
        self.helperDirectory = helperDirectory
    }

    public var helper: AppBundle {
        AppBundle(name: "macWinBoat Helper", directory: helperDirectory, hidden: true)
    }

    /// Creates or refreshes a launcher per app and removes launchers whose app
    /// is gone. Only bundles that carry our key are ever removed or replaced.
    public func sync(_ apps: [WindowsApp], icons: URL, tool: String) throws -> (written: [String], removed: [String]) {
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try helper.write(executable: tool, library: DockBridge.library(forExecutable: tool))

        var written: [AppBundle] = []
        for app in apps {
            var info = [Self.programKey: app.program]
            if !app.arguments.isEmpty { info[Self.argumentsKey] = app.arguments }
            if let id = app.appID { info[Self.appIDKey] = id }
            let base = AppBundle(name: app.name, directory: directory, extraInfo: info)
            // Two Start Menu entries may share a name; the first one keeps it.
            if written.contains(where: { $0.url.path.lowercased() == base.url.path.lowercased() }) { continue }
            if fm.fileExists(atPath: base.url.path), !isLauncher(base.url) { continue }
            // Icon names come from the guest; keep them inside the scan folder.
            let icon = app.icon.map { icons.appendingPathComponent(($0 as NSString).lastPathComponent) }
            try base.write(executable: tool, icon: icon.flatMap(Self.icns(fromPNG:)))
            written.append(base)
        }

        let keep = Set(written.map { $0.url.lastPathComponent.lowercased() })
        var removed: [String] = []
        for url in try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        where url.pathExtension == "app" && !keep.contains(url.lastPathComponent.lowercased()) && isLauncher(url) {
            try fm.removeItem(at: url)
            removed.append(url.deletingPathExtension().lastPathComponent)
        }
        return (written.map(\.name), removed)
    }

    /// The launchers on disk, by name.
    public func installed() -> [URL] {
        let found = (try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)) ?? []
        return found.filter { $0.pathExtension == "app" && isLauncher($0) }
            .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }

    func isLauncher(_ url: URL) -> Bool {
        let plist = url.appendingPathComponent("Contents/Info.plist")
        guard let data = try? Data(contentsOf: plist),
              let info = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
        else { return false }
        return info[Self.programKey] is String
    }

    /// Arguments for `/usr/bin/open` that make the helper open an app and wait until it has.
    public func openArguments(program: String, name: String, arguments: String?) -> [String] {
        ["-W", "-n", helper.url.path, "--args", "open", program, "--name", name, "--gui"]
            + (arguments.map { ["--args", $0] } ?? [])
    }

    static func icns(fromPNG url: URL) -> Data? {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
        let sizes = [256, 128, 32, 16]
        let images = sizes.compactMap { size in
            CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceThumbnailMaxPixelSize: size,
            ] as CFDictionary)
        }
        let data = NSMutableData()
        guard images.count == sizes.count,
              let icns = CGImageDestinationCreateWithData(data, UTType.icns.identifier as CFString, images.count, nil)
        else { return nil }
        images.forEach { CGImageDestinationAddImage(icns, $0, nil) }
        return CGImageDestinationFinalize(icns) ? data as Data : nil
    }
}
