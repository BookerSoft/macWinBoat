import Foundation

public enum Paths {
    /// Where the VM's disk, firmware variables and TPM state live.
    public static var vmDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/macWinBoat/vm", isDirectory: true)
    }

    /// Finds `edk2-aarch64-code.fd` in QEMU's share directory, given the binary's path.
    public static func firmwareCode(forQEMUAt qemuPath: String) -> String? {
        let resolved = URL(fileURLWithPath: qemuPath).resolvingSymlinksInPath()
        // <prefix>/bin/qemu-system-aarch64 -> <prefix>/share/qemu
        let prefix = resolved.deletingLastPathComponent().deletingLastPathComponent()
        let candidates = [
            prefix.appendingPathComponent("share/qemu/edk2-aarch64-code.fd").path,
            "/opt/homebrew/share/qemu/edk2-aarch64-code.fd",
            "/usr/local/share/qemu/edk2-aarch64-code.fd",
        ]
        return candidates.first(where: FileManager.default.fileExists(atPath:))
    }
}
