import Foundation

/// A small `.app` wrapped around a copy of a command-line executable.
///
/// macOS takes the name in the menu bar, Dock and app switcher from the bundle
/// that contains the running executable. Run directly, every Windows app would
/// be called "sdl-freerdp"; run from its own bundle, Notepad is "Notepad".
public struct AppBundle: Sendable {
    public let name: String
    public let directory: URL
    /// Keeps a short-lived app from flashing up its own Dock icon.
    public let hidden: Bool
    public let extraInfo: [String: String]
    private let customIdentifier: String?

    public init(name: String, directory: URL = Paths.appsDirectory, hidden: Bool = false, extraInfo: [String: String] = [:],
                identifier: String? = nil) {
        self.name = name
        self.directory = directory
        self.hidden = hidden
        self.extraInfo = extraInfo
        self.customIdentifier = identifier
    }

    /// The name with characters that are unsafe in a file name replaced.
    var fileName: String {
        let cleaned = name.map { "/:\\\0".contains($0) ? "-" : $0 }
        let result = String(cleaned).trimmingCharacters(in: CharacterSet(charactersIn: ". "))
        return result.isEmpty ? "Windows App" : result
    }

    /// Stable and unique per name, using only characters allowed in a bundle id.
    public var identifier: String {
        customIdentifier ?? "com.macwinboat.app." + fileName.lowercased().utf8.map { byte in
            let c = Character(UnicodeScalar(byte))
            return c.isASCII && (c.isLetter || c.isNumber) ? String(c) : String(format: "-%02x", byte)
        }.joined()
    }

    public var url: URL { directory.appendingPathComponent("\(fileName).app", isDirectory: true) }
    public var executable: URL { url.appendingPathComponent("Contents/MacOS/\(fileName)") }

    public var library: URL { url.appendingPathComponent("Contents/Frameworks/\(DockBridge.libraryName)") }

    var infoPlist: [String: Any] {
        var info: [String: Any] = [
            "CFBundleName": name,
            "CFBundleDisplayName": name,
            "CFBundleIdentifier": identifier,
            "CFBundleExecutable": fileName,
            "CFBundlePackageType": "APPL",
            "CFBundleShortVersionString": "1.0",
            "CFBundleVersion": "1",
            "NSHighResolutionCapable": true,
            "CFBundleIconFile": "AppIcon",
        ]
        if hidden { info["LSUIElement"] = true }
        info.merge(extraInfo) { current, _ in current }
        return info
    }

    /// Writes the bundle. The executable is copied each time so that the bundle
    /// keeps working after the original is upgraded.
    public func write(executable original: String, icon: Data? = nil, library source: URL? = nil) throws {
        let fm = FileManager.default
        let tool = URL(fileURLWithPath: original).resolvingSymlinksInPath()
        try fm.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        let plist = try PropertyListSerialization.data(fromPropertyList: infoPlist, format: .xml, options: 0)
        try plist.write(to: url.appendingPathComponent("Contents/Info.plist"), options: .atomic)
        let iconFile = url.appendingPathComponent("Contents/Resources/AppIcon.icns")
        if let icon {
            try fm.createDirectory(at: iconFile.deletingLastPathComponent(), withIntermediateDirectories: true)
            try icon.write(to: iconFile, options: .atomic)
        } else if fm.fileExists(atPath: iconFile.path) {
            try fm.removeItem(at: iconFile)
        }
        // Remove rather than overwrite: a running copy keeps its old file.
        if fm.fileExists(atPath: executable.path) { try fm.removeItem(at: executable) }
        try fm.copyItem(at: tool, to: executable)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: executable.path)
        if fm.fileExists(atPath: library.path) { try fm.removeItem(at: library) }
        if let source {
            try fm.createDirectory(at: library.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: source, to: library)
            try VM().run("/usr/bin/codesign", ["--force", "--sign", "-", library.path])
        }
        // Ad-hoc signature covering the new Info.plist; arm64 code must be signed.
        try VM().run("/usr/bin/codesign", ["--force", "--sign", "-", url.path])
    }
}
