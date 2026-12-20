import CryptoKit
import Foundation

/// A Windows installer disc image, as far as setup needs to know it.
public struct WindowsISO: Sendable, Equatable {
    public var url: URL
    /// What the disc calls itself, e.g. "Windows 11 Pro".
    public var title: String
    public var edition: Unattend.Edition

    /// Opens the disc image and finds out which Windows is on it.
    public static func inspect(_ url: URL) throws -> WindowsISO {
        try DiskImage.mounted(url) { disc in
            let fm = FileManager.default
            let images = ["install.wim", "install.esd"].map { disc.appendingPathComponent("sources/\($0)") }
            guard let image = images.first(where: { fm.fileExists(atPath: $0.path) }) else {
                throw VM.VMError.failed("This isn't a Windows installer disc.")
            }
            let (title, edition) = try choose(from: WIM.images(in: image))
            return WindowsISO(url: url, title: title, edition: edition)
        }
    }

    /// Picks the Windows to install, or explains why none will do.
    static func choose(from images: [WIM.Image], platform: Platform = .host) throws -> (title: String, edition: Unattend.Edition) {
        let images = images.filter { $0.architecture == platform.wimArchitecture }
        guard !images.isEmpty else {
            throw VM.VMError.failed(platform == .appleSilicon
                ? "This disc is for Intel or AMD PCs. Macs with Apple silicon need the Arm64 version of Windows 11."
                : "This disc is Windows for Arm. Intel Macs need the regular 64-bit Windows 11.")
        }
        let wanted = Unattend.Edition.pro.imageSelector.value
        if let pro = images.first(where: { $0.name == wanted }) { return (pro.name, .pro) }
        // Evaluation discs hold one image and install without a key.
        if images.count == 1, images[0].editionID.hasSuffix("Eval") { return (images[0].name, .ltscEval) }
        let found = images.map(\.name).joined(separator: ", ")
        throw VM.VMError.failed("macWinBoat can install Windows 11 Pro or a Windows 11 evaluation. This disc has: \(found).")
    }
}

/// Reads the list of Windows images from a `.wim` or `.esd` file.
enum WIM {

    struct Image: Sendable, Equatable {
        var name: String
        var editionID: String
        var architecture: Int
    }

    static func images(in url: URL) throws -> [Image] {
        let damaged = VM.VMError.failed("The disc image is damaged or its download didn't finish. Download it again.")
        do {
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            guard let header = try file.read(upToCount: 96), header.count == 96,
                  header.prefix(8) == Data("MSWIM\0\0\0".utf8) else { throw damaged }
            // At byte 72: size (7 bytes) and flags of the XML listing, then its offset.
            func number(at offset: Int) -> UInt64 {
                header[offset..<offset + 8].reversed().reduce(0) { $0 << 8 | UInt64($1) }
            }
            let size = number(at: 72) & 0x00FF_FFFF_FFFF_FFFF
            guard size > 0, size < 16 << 20 else { throw damaged }
            try file.seek(toOffset: number(at: 80))
            guard let xml = try file.read(upToCount: Int(size)), xml.count == Int(size) else { throw damaged }
            // Foundation has no UTF-16 XML parsing without a declaration.
            guard let text = String(data: xml, encoding: .utf16) else { throw damaged }
            let document = try XMLDocument(xmlString: text)
            let images = try document.nodes(forXPath: "/WIM/IMAGE").map { node in
                func value(_ path: String) -> String { (try? node.nodes(forXPath: path).first?.stringValue) ?? "" }
                return Image(name: value("NAME"), editionID: value("WINDOWS/EDITIONID"),
                             architecture: Int(value("WINDOWS/ARCH")) ?? -1)
            }
            guard !images.isEmpty else { throw damaged }
            return images
        } catch let error as VM.VMError { throw error } catch { throw damaged }
    }
}

public enum DiskImage {
    /// Mounts a disc image read-only, out of sight, for the duration of `body`.
    public static func mounted<T>(_ image: URL, _ body: (URL) throws -> T) throws -> T {
        let point = FileManager.default.temporaryDirectory.appendingPathComponent("macwinboat-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: point, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: point) }
        do {
            try VM().run("/usr/bin/hdiutil", ["attach", "-quiet", "-readonly", "-nobrowse", "-noautoopen",
                                              "-mountpoint", point.path, image.path])
        } catch {
            throw VM.VMError.failed("\(image.lastPathComponent) can't be opened. It may be damaged or incomplete.")
        }
        // Read-only, so forcing it loses nothing; Spotlight often keeps it busy.
        defer { try? VM().run("/usr/bin/hdiutil", ["detach", "-quiet", "-force", point.path]) }
        return try body(point)
    }
}

/// The disc with drivers that Windows needs inside QEMU.
public enum DriverDisc {
    /// A fixed version, so that its checksum can be verified.
    public static let download = URL(string: "https://fedorapeople.org/groups/virt/virtio-win/direct-downloads/archive-virtio/virtio-win-0.1.302-1/virtio-win-0.1.302.iso")!
    static let checksum = "303f7ae40dad495d6ae474fdc571df58958a4dbc5c37a522d80f9a203867949d"

    /// Checks that a disc image has the network driver for this Mac's Windows.
    public static func check(_ url: URL) throws {
        let folder = Platform.host.driverFolder
        try DiskImage.mounted(url) { disc in
            guard FileManager.default.fileExists(atPath: disc.appendingPathComponent("NetKVM/w11/\(folder)").path) else {
                throw VM.VMError.failed("This disc has no Windows 11 \(folder) drivers.")
            }
        }
    }

    /// Checks a fresh download byte for byte.
    public static func verifyDownload(_ url: URL) throws {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try autoreleasepool(invoking: { try file.read(upToCount: 4 << 20) }), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        guard hash.finalize().map({ String(format: "%02x", $0) }).joined() == checksum else {
            throw VM.VMError.failed("The driver download was damaged or changed. Try again.")
        }
    }
}

/// Where a new VM can live.
public enum SetupLocation {
    /// The folder to use when the user picks `chosen`: a folder of our own
    /// inside it, unless it already is one.
    public static func vmFolder(in chosen: URL) -> URL {
        if VM(directory: chosen).exists || chosen.lastPathComponent == "macWinBoat" { return chosen }
        return chosen.appendingPathComponent("macWinBoat", isDirectory: true)
    }

    /// Says why a VM can't live there, or returns nil.
    public static func problem(with folder: URL) -> String? {
        // QEMU's control sockets live here, and their paths have a hard limit.
        if VM(directory: folder).qmpSocket.path.utf8.count > 103 { return "This folder's path is too long. Pick one closer to the top of the drive." }
        var parent = folder
        while !FileManager.default.fileExists(atPath: parent.path), parent.path != "/" { parent.deleteLastPathComponent() }
        var info = statfs()
        guard statfs(parent.path, &info) == 0 else { return "This folder can't be read." }
        let type = withUnsafeBytes(of: &info.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        guard ["apfs", "hfs"].contains(type) else { return "This drive is formatted as \(type). Windows needs a drive in a Mac format, such as APFS." }
        guard access(parent.path, W_OK) == 0 else { return "You don't have permission to save here." }
        return nil
    }

    /// Free space in bytes on the drive that holds `folder`.
    public static func freeBytes(at folder: URL) -> Int64 { Doctor(vmDirectory: folder).freeBytes }
}
