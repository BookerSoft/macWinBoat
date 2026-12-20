import Foundation

/// Finds QEMU, swtpm, FreeRDP and Samba: the copies inside the app when it
/// came with them, or else Homebrew's.
///
/// Launchers and the connection helper are copies of the macWinBoat program
/// in other folders, so they find the app's copies through a link in
/// Application Support that the app keeps up to date.
public enum Tools {
    /// Name of the folder inside Contents/Resources that holds bin, lib and
    /// share. An app for both kinds of Mac has one folder for each.
    public static var folderName: String { "deps-\(Platform.host.rawValue)" }

    public static var link: URL { Paths.appSupport.appendingPathComponent("tools") }

    /// The bundled tools folder, if there is one.
    public static var directory: URL? {
        if let own = ownDirectory { return own }
        let target = link.resolvingSymlinksInPath()
        return FileManager.default.fileExists(atPath: target.appendingPathComponent("bin").path) ? target : nil
    }

    /// The tools inside the running app, if it has them.
    static var ownDirectory: URL? {
        let url = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/\(folderName)", isDirectory: true)
        return FileManager.default.fileExists(atPath: url.appendingPathComponent("bin").path) ? url : nil
    }

    /// Points the link at this app's tools, so its copies find them too.
    public static func registerOwn() {
        guard let own = ownDirectory else { return }
        let fm = FileManager.default
        if (try? fm.destinationOfSymbolicLink(atPath: link.path)) == own.path { return }
        try? fm.createDirectory(at: Paths.appSupport, withIntermediateDirectories: true)
        if (try? fm.attributesOfItem(atPath: link.path)[.type] as? FileAttributeType) == .typeSymbolicLink {
            unlink(link.path)
        }
        try? fm.createSymbolicLink(at: link, withDestinationURL: own)
    }

    /// Where libraries are, for programs copied out of the app.
    public static var libraryDirectory: URL? { directory?.appendingPathComponent("lib", isDirectory: true) }

    /// The program's path; bundled first. `homebrew` is where Homebrew puts it.
    public static func path(_ name: String, homebrew: String) -> String {
        if let bundled = directory?.appendingPathComponent("bin/\(name)").path,
           FileManager.default.isExecutableFile(atPath: bundled) { return bundled }
        return homebrew
    }

    static var brew: String { Platform.host.homebrew }
    public static var qemu: String { path(Platform.host.qemuProgram, homebrew: "\(brew)/bin/\(Platform.host.qemuProgram)") }
    public static var qemuImg: String { path("qemu-img", homebrew: "\(brew)/bin/qemu-img") }
    public static var swtpm: String { path("swtpm", homebrew: "\(brew)/bin/swtpm") }
    public static var smbd: String { path("samba-dot-org-smbd", homebrew: "\(brew)/sbin/samba-dot-org-smbd") }
    public static var pdbedit: String { path("pdbedit", homebrew: "\(brew)/bin/pdbedit") }
    /// Nil when there is no bundled one; Doctor then searches Homebrew.
    public static var freeRDP: String? {
        directory.map { $0.appendingPathComponent("bin/sdl-freerdp").path }.flatMap {
            FileManager.default.isExecutableFile(atPath: $0) ? $0 : nil
        }
    }
}
