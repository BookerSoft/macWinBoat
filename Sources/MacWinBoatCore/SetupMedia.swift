import CryptoKit
import Foundation

/// A Windows installer disc image, as far as setup needs to know it.
public struct WindowsISO: Sendable, Equatable {
    public var url: URL
    /// What the disc calls the Windows it will install, e.g. "Windows 11 Pro".
    public var title: String
    public var edition: Unattend.Edition
    /// No key is known for this edition: setup would stop and ask for one.
    public var needsKey: Bool

    /// Opens the disc image and finds out which Windows is on it.
    public static func inspect(_ url: URL) throws -> WindowsISO {
        try DiskImage.mounted(url) { disc in
            let fm = FileManager.default
            let images = ["install.wim", "install.esd"].map { disc.appendingPathComponent("sources/\($0)") }
            guard let image = images.first(where: { fm.fileExists(atPath: $0.path) }) else {
                throw VM.VMError.failed("This isn't a Windows installer disc.")
            }
            let choice = try choose(from: WIM.images(in: image))
            return WindowsISO(url: url, title: choice.edition.name, edition: choice.edition, needsKey: choice.needsKey)
        }
    }

    /// Uses the user's own product key instead of a generic one.
    public func with(key: String) -> WindowsISO {
        var copy = self
        let trimmed = key.trimmingCharacters(in: .whitespaces).uppercased()
        copy.edition.productKey = trimmed.isEmpty ? edition.productKey : trimmed
        copy.needsKey = needsKey && trimmed.isEmpty
        return copy
    }

    /// Picks the Windows to install from any disc, or explains why none will do.
    ///
    /// Apps can be shown as Mac windows only by Windows that can host Remote
    /// Desktop, so Home is never picked. Among the rest, Pro comes first.
    static func choose(from all: [WIM.Image], platform: Platform = .host) throws -> (edition: Unattend.Edition, needsKey: Bool) {
        let images = all.filter { $0.architecture == platform.wimArchitecture }
        guard !images.isEmpty else {
            throw VM.VMError.failed(platform == .appleSilicon
                ? "This disc is for Intel or AMD PCs. Macs with Apple silicon need the Arm64 version of Windows."
                : "This disc is Windows for Arm. Intel Macs need the regular 64-bit Windows.")
        }
        let usable = images.filter { !$0.editionID.hasPrefix("Core") && !$0.editionID.hasPrefix("Starter") && $0.installationType != "Server Core" }
        guard let best = usable.min(by: { rank($0) < rank($1) }) else {
            throw VM.VMError.failed("This disc only has Windows Home, which can't show its apps on the Mac (Home has no Remote Desktop). Use a disc with Pro, Enterprise, Education or another edition.")
        }
        // Microsoft's consumer discs (the ones with Home) take retail keys;
        // business and evaluation discs take the volume ones.
        let consumer = images.contains { $0.editionID.hasPrefix("Core") }
        let key = best.editionID.hasSuffix("Eval") ? nil : genericKey(for: best, consumer: consumer)
        let unknown = !best.editionID.hasSuffix("Eval") && key == nil
        return (Unattend.Edition(name: best.name, index: best.index, productKey: key), unknown)
    }

    /// Lower is better.
    static func rank(_ image: WIM.Image) -> Int {
        let order = ["Professional", "ProfessionalWorkstation", "Enterprise", "IoTEnterprise", "Education",
                     "ProfessionalEducation", "EnterpriseS", "IoTEnterpriseS", "ServerStandard", "ServerDatacenter"]
        var id = image.editionID
        var penalty = 0
        if id.hasSuffix("Eval") { id.removeLast(4) }
        if id.hasSuffix("N") && order.contains(String(id.dropLast())) { id.removeLast(); penalty = 50 }
        return (order.firstIndex(of: id) ?? 40) + penalty
    }

    /// Generic keys only choose the edition; Windows is not activated until
    /// the user enters their own key. Retail keys: Microsoft's generic
    /// install keys. Volume keys: Microsoft's KMS client setup keys
    /// (learn.microsoft.com/windows-server/get-started/kms-client-activation-keys).
    static func genericKey(for image: WIM.Image, consumer: Bool) -> String? {
        if consumer {
            return ["Professional": "VK7JG-NPHTM-C97JM-9MPGT-3V66T"][image.editionID]
        }
        let build = image.build
        switch image.editionID {
        case "Professional": return "W269N-WFGWX-YVC9B-4J6C9-T83GX"
        case "ProfessionalN": return "MH37W-N47XK-V7XM9-C7227-GCQG9"
        case "ProfessionalWorkstation": return "NRG8B-VKK3Q-CXVCJ-9G2XF-6Q84J"
        case "ProfessionalWorkstationN": return "9FNHH-K3HBT-3W4TD-6383H-6XYWF"
        case "ProfessionalEducation": return "6TP4R-GNPTD-KYYHQ-7B7DP-J447Y"
        case "ProfessionalEducationN": return "YVWGF-BXNMC-HTQYQ-CPQ99-66QFC"
        case "Education": return "NW6C2-QMPVW-D7KKK-3GKT6-VCFB2"
        case "EducationN": return "2WH4N-8QGBV-H22JP-CT43Q-MDWWJ"
        case "Enterprise": return "NPPR9-FWDCX-D2C8J-H872K-2YT43"
        case "EnterpriseN": return "DPH2V-TTNVB-4X9Q3-TJR4H-KHJW4"
        case "EnterpriseG": return "YYVX9-NTFWV-6MDM3-9PT4T-4M68B"
        case "EnterpriseGN": return "44RPN-FTY23-9VTTB-MP9BX-T84FV"
        case "EnterpriseS":
            return build == 14393 ? "DCPHK-NFMTC-H88MJ-PFHPY-QJ4BJ" : build == 10240 ? "WNMTR-4C88C-JK8YV-HQ7T2-76DF9"
                : "M7XTQ-FN8P6-TTKYV-9D4CC-J462D"
        case "EnterpriseSN":
            return build == 14393 ? "QFFDN-GRT3P-VKWWX-X7T3R-8B639" : build == 10240 ? "2F77B-TNFGY-69QQF-B8YKP-D69TJ"
                : "92NFX-8DJQP-P6BBQ-THF9C-7CG2H"
        case "IoTEnterpriseS": return build >= 19044 ? "KBN8V-HFGQ4-MGXVD-347P6-PDQGT" : nil
        case "ServerStandard": return build >= 26100 ? "TVRH6-WHNXV-R9WG3-9XRFY-MY832" : build >= 20348 ? "VDYBN-27WPP-V4HQT-9VMD4-VMK7H" : nil
        case "ServerDatacenter": return build >= 26100 ? "D764K-2NDRG-47T6Q-P8T8W-YP6DF" : build >= 20348 ? "WX4NM-KYWYW-QJJR4-XV3QB-6VM33" : nil
        default: return nil
        }
    }
}

/// Reads the list of Windows images from a `.wim` or `.esd` file.
enum WIM {

    struct Image: Sendable, Equatable {
        var name: String
        var editionID: String
        var architecture: Int
        /// Its number on the disc, counting from 1.
        var index = 1
        /// "Client", "Server" (with the desktop) or "Server Core".
        var installationType = ""
        /// Windows build, e.g. 26100 for Windows 11 24H2 and Server 2025.
        var build = 0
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
                             architecture: Int(value("WINDOWS/ARCH")) ?? -1,
                             index: Int(value("@INDEX")) ?? 1,
                             installationType: value("WINDOWS/INSTALLATIONTYPE"),
                             build: Int(value("WINDOWS/VERSION/BUILD")) ?? 0)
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
