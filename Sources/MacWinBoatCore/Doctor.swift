import Foundation

/// Checks whether this Mac has what macWinBoat needs.
public struct Doctor {
    public enum Status: String, Sendable { case ok = "OK", warn = "WARN", fail = "FAIL" }

    public struct Check: Sendable {
        public var name: String
        public var status: Status
        public var detail: String
    }

    /// Free space a Windows 11 VM realistically needs.
    public static let recommendedFreeBytes: Int64 = 64 * 1024 * 1024 * 1024

    public var searchPath: [String]
    public var vmDirectory: URL

    public init(
        searchPath: [String] = (ProcessInfo.processInfo.environment["PATH"] ?? "")
            .split(separator: ":").map(String.init) + ["/opt/homebrew/bin", "/usr/local/bin"],
        vmDirectory: URL = Paths.vmDirectory
    ) {
        // The app's own copies come first.
        self.searchPath = (Tools.directory.map { [$0.appendingPathComponent("bin").path] } ?? []) + searchPath
        self.vmDirectory = vmDirectory
    }

    public func run() -> [Check] {
        var checks: [Check] = []

        let platform = Platform.host
        let mac = platform == .appleSilicon ? "Apple silicon" : "Intel"
        checks.append(Check(name: "Mac", status: platform.hasHypervisor ? .ok : .fail,
                            detail: platform.hasHypervisor ? "\(mac); runs \(platform.windowsName)"
                                : "\(mac), but this Mac can't run virtual machines (no hardware virtualization)"))

        let qemu = which(platform.qemuProgram)
        checks.append(Check(
            name: "QEMU", status: qemu == nil ? .fail : .ok,
            detail: qemu ?? "not found; run `brew install qemu`"))

        let firmware = qemu.flatMap { Paths.firmwareCode(forQEMUAt: $0) }
        checks.append(Check(
            name: "UEFI firmware", status: firmware == nil ? .fail : .ok,
            detail: firmware ?? "\(platform.firmwareCodeName) not found next to QEMU"))

        let swtpm = which("swtpm")
        checks.append(Check(
            name: "Software TPM", status: swtpm == nil ? .warn : .ok,
            detail: swtpm ?? "not found; Windows 11 setup needs a TPM. Run `brew install swtpm`"))

        let freerdp = freeRDPClient
        checks.append(Check(
            name: "FreeRDP", status: freerdp == nil ? .warn : .ok,
            detail: freerdp ?? "not found; needed to show Windows apps as Mac windows. Run `brew install freerdp`"))

        let samba = FileSharing().isInstalled
        checks.append(Check(
            name: "Samba", status: samba ? .ok : .warn,
            detail: samba ? FileSharing().smbd : "not found; without it, saving to the Mac folder is slow. Run `brew install samba`"))

        let xquartz = FileManager.default.fileExists(atPath: "/Applications/Utilities/XQuartz.app")
        checks.append(Check(
            name: "XQuartz", status: xquartz ? .ok : .warn,
            detail: xquartz ? "installed" : "not found; xfreerdp needs it. Run `brew install --cask xquartz`"))

        checks.append(diskCheck())
        return checks
    }

    /// Whether setup can go ahead, and the Homebrew packages that are missing.
    public var missingPackages: [String] {
        var missing: [String] = []
        if which(Platform.host.qemuProgram).flatMap({ Paths.firmwareCode(forQEMUAt: $0) }) == nil { missing.append("qemu") }
        if which("swtpm") == nil { missing.append("swtpm") }
        if freeRDPClient == nil { missing.append("freerdp") }
        if !FileSharing().isInstalled { missing.append("samba") }
        return missing
    }

    public var homebrew: String? { which("brew") }

    /// Free space on the volume of the VM directory.
    public var freeBytes: Int64 { storage.free }

    private var storage: (free: Int64, removable: Bool) {
        // Measure the nearest existing ancestor of the VM directory.
        var url = vmDirectory
        while !FileManager.default.fileExists(atPath: url.path), url.path != "/" {
            url.deleteLastPathComponent()
        }
        let values = try? url.resourceValues(forKeys: [
            .volumeAvailableCapacityForImportantUsageKey, .volumeAvailableCapacityKey,
            .volumeIsRemovableKey, .volumeIsEjectableKey,
        ])
        // The "important usage" figure is only reported for the boot volume.
        let free = values?.volumeAvailableCapacityForImportantUsage
            ?? values?.volumeAvailableCapacity.map(Int64.init) ?? 0
        return (free, values?.volumeIsRemovable == true || values?.volumeIsEjectable == true)
    }

    func diskCheck() -> Check {
        let (free, removable) = storage
        let gb = Double(free) / 1_073_741_824
        var detail = String(format: "%.0f GB free at %@ (64 GB recommended)", gb, vmDirectory.path)
        var status: Status = free >= Self.recommendedFreeBytes ? .ok : .warn
        if removable {
            detail += ". This is a removable volume: keep it mounted while the VM runs"
            if status == .ok { status = .warn }
        }
        return Check(name: "VM storage", status: status, detail: detail)
    }

    /// The FreeRDP 3 client to use; the SDL one needs no X server.
    public var freeRDPClient: String? {
        if let bundled = Tools.freeRDP { return bundled }
        return ["sdl-freerdp3", "sdl3-freerdp", "sdl-freerdp", "xfreerdp3", "xfreerdp"].lazy.compactMap(which).first
    }

    func which(_ tool: String) -> String? {
        for dir in searchPath {
            let path = (dir as NSString).appendingPathComponent(tool)
            if FileManager.default.isExecutableFile(atPath: path) { return path }
        }
        return nil
    }
}
