import Foundation

/// Saved user settings, stored as JSON in ~/Library/Application Support/macWinBoat/config.json.
public struct Settings: Codable, Sendable, Equatable {
    /// Where the VM's disk, firmware variables and TPM state live.
    public var vmDirectory: String?

    /// A Mac folder that Windows apps can use. Nothing is shared unless this is set.
    public var sharedFolder: String?

    /// Seconds after logging in to the Mac before Windows starts; nil: it doesn't.
    public var startWindowsAfterLogin: Int?

    public init(vmDirectory: String? = nil, sharedFolder: String? = nil) {
        self.vmDirectory = vmDirectory
        self.sharedFolder = sharedFolder
    }

    public static func load(from url: URL = Paths.configFile) -> Settings {
        guard let data = try? Data(contentsOf: url) else { return Settings() }
        return (try? JSONDecoder().decode(Settings.self, from: data)) ?? Settings()
    }

    public func save(to url: URL = Paths.configFile) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

public enum Paths {
    public static var appSupport: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/macWinBoat", isDirectory: true)
    }

    public static var configFile: URL { appSupport.appendingPathComponent("config.json") }

    public static var defaultVMDirectory: URL { appSupport.appendingPathComponent("vm", isDirectory: true) }

    /// Generated Mac app bundles, one per Windows app.
    public static var appsDirectory: URL { appSupport.appendingPathComponent("apps", isDirectory: true) }

    /// Where launchers go. Spotlight and Finder pick up ~/Applications.
    public static var launchersDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/macWinBoat", isDirectory: true)
    }

    /// The VM directory from settings, or the default under Application Support.
    public static var vmDirectory: URL {
        if let custom = Settings.load().vmDirectory {
            return URL(fileURLWithPath: (custom as NSString).expandingTildeInPath, isDirectory: true)
        }
        return defaultVMDirectory
    }

    /// Finds QEMU's UEFI image (`edk2-aarch64-code.fd` on Apple silicon) in
    /// its share directory, given the binary's path.
    public static func firmwareCode(forQEMUAt qemuPath: String, platform: Platform = .host) -> String? {
        let resolved = URL(fileURLWithPath: qemuPath).resolvingSymlinksInPath()
        // <prefix>/bin/qemu-system-aarch64 -> <prefix>/share/qemu
        let prefix = resolved.deletingLastPathComponent().deletingLastPathComponent()
        let name = platform.firmwareCodeName
        let candidates = [
            prefix.appendingPathComponent("share/qemu/\(name)").path,
            "\(platform.homebrew)/share/qemu/\(name)",
        ]
        return candidates.first(where: FileManager.default.fileExists(atPath:))
    }
}
