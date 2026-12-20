import Foundation

/// The Mac folder Windows apps can open and save files in, as \\tsclient\Mac.
///
/// The home folder also holds SSH keys, browser profiles and app data. So it
/// isn't shared itself: Windows gets a folder of links to the visible items in
/// it. That folder is read-only, because a file created next to the links
/// would not end up in the home folder. HomeShare.c, inside FreeRDP, redirects
/// what Windows does at that level to the home folder itself.
public struct SharedFolder: Sendable {
    public static let shareName = "Mac"

    public let folder: URL
    public let home: URL
    public let links: URL
    /// Holds the Windows password, so it is never shared.
    public let vmDirectory: URL

    public init(folder: URL,
                home: URL = FileManager.default.homeDirectoryForCurrentUser,
                links: URL = Paths.appSupport.appendingPathComponent("home", isDirectory: true),
                vmDirectory: URL = Paths.vmDirectory) {
        self.folder = folder.resolvingSymlinksInPath()
        self.home = home.resolvingSymlinksInPath()
        self.links = links
        self.vmDirectory = vmDirectory.resolvingSymlinksInPath()
    }

    /// The folder chosen in settings, if any.
    public static var chosen: SharedFolder? {
        Settings.load().sharedFolder.map { SharedFolder(folder: URL(fileURLWithPath: $0, isDirectory: true)) }
    }

    public var isHome: Bool { folder.path == home.path }

    /// Says why this folder can't be shared, or returns nil.
    public var problem: String? {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: folder.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            return "\(folder.path) is not a folder"
        }
        if isHome { return nil }
        if Self.contains(folder, home) { return "\(folder.path) contains your whole home folder, with its keys and passwords" }
        if Self.contains(folder, vmDirectory) || Self.contains(vmDirectory, folder) {
            return "\(folder.path) holds the Windows password or disk"
        }
        // FreeRDP splits its drive option at commas.
        if folder.path.contains(",") { return "the folder's path has a comma in it" }
        return nil
    }

    static func contains(_ outer: URL, _ inner: URL) -> Bool {
        outer.path == "/" || inner.path == outer.path || inner.path.hasPrefix(outer.path + "/")
    }

    /// Visible items of the home folder that Windows gets to see.
    func homeItems() throws -> [URL] {
        let keys: Set<URLResourceKey> = [.isHiddenKey, .isSymbolicLinkKey]
        return try FileManager.default.contentsOfDirectory(at: home, includingPropertiesForKeys: Array(keys)).filter {
            let name = $0.lastPathComponent
            let values = try $0.resourceValues(forKeys: keys)
            return !name.hasPrefix(".") && values.isHidden != true && values.isSymbolicLink != true
                && !["Library", "Applications"].contains(name)
                && !Self.contains(home.appendingPathComponent(name), vmDirectory)
        }
    }

    /// Everything else in the home folder, except names that start with a dot.
    func privateItems() throws -> [String] {
        let visible = Set(try homeItems().map(\.lastPathComponent))
        let all = try FileManager.default.contentsOfDirectory(atPath: home.path)
        return Set(all).union(["Library", "Applications"]).filter { !$0.hasPrefix(".") && !visible.contains($0) }.sorted()
    }

    /// Brings the links up to date and returns the path to share.
    public func prepare() throws -> String {
        if let problem { throw VM.VMError.failed("cannot share the Mac folder: \(problem)") }
        guard isHome else { return folder.path }
        let fm = FileManager.default
        if !fm.fileExists(atPath: links.path) {
            try fm.createDirectory(at: links, withIntermediateDirectories: true)
        }
        let wanted = Set(try homeItems().map(\.lastPathComponent))
        let present = Set(try fm.contentsOfDirectory(atPath: links.path))
        if wanted != present {
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: links.path)
            defer { try? fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: links.path) }
            for name in present.subtracting(wanted) {
                let path = links.appendingPathComponent(name).path
                // Only ever remove a link, never something it points to.
                if unlink(path) != 0 { throw VM.VMError.failed("cannot remove the old link \(path)") }
            }
            for name in wanted.subtracting(present) {
                try fm.createSymbolicLink(atPath: links.appendingPathComponent(name).path,
                                          withDestinationPath: home.appendingPathComponent(name).path)
            }
        }
        try fm.setAttributes([.posixPermissions: 0o500], ofItemAtPath: links.path)
        return links.path
    }
}
