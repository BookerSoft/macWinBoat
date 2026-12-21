import Foundation

/// The kind of Mac, and so the kind of Windows it runs: Windows 11 on Arm on
/// Apple silicon, regular Intel/AMD Windows 11 on Intel Macs. Both use the
/// Mac's own hypervisor, so Windows runs at close to full speed.
public enum Platform: String, Sendable, CaseIterable {
    case appleSilicon = "arm64"
    case intel = "x86_64"

    /// This Mac. `MWB_PLATFORM=x86_64` pretends to be an Intel Mac, for tests.
    public static var host: Platform {
        if let forced = ProcessInfo.processInfo.environment["MWB_PLATFORM"].flatMap(Platform.init(rawValue:)) {
            return forced
        }
        #if arch(arm64)
        return .appleSilicon
        #else
        // An Intel copy running under Rosetta is still on Apple silicon.
        var translated: Int32 = 0
        var size = MemoryLayout<Int32>.size
        if sysctlbyname("sysctl.proc_translated", &translated, &size, nil, 0) == 0, translated == 1 { return .appleSilicon }
        return .intel
        #endif
    }

    public var qemuProgram: String { self == .appleSilicon ? "qemu-system-aarch64" : "qemu-system-x86_64" }
    public var firmwareCodeName: String { self == .appleSilicon ? "edk2-aarch64-code.fd" : "edk2-x86_64-code.fd" }
    public var firmwareVarsName: String { self == .appleSilicon ? "edk2-arm-vars.fd" : "edk2-i386-vars.fd" }
    /// Where Homebrew puts programs on this kind of Mac.
    public var homebrew: String { self == .appleSilicon ? "/opt/homebrew" : "/usr/local" }

    /// Architecture number in a Windows image's description.
    var wimArchitecture: Int { self == .appleSilicon ? 12 : 9 }
    /// Folder name of the drivers on the virtio-win disc.
    public var driverFolder: String { self == .appleSilicon ? "ARM64" : "amd64" }
    /// `processorArchitecture` in autounattend.xml.
    var unattendArchitecture: String { self == .appleSilicon ? "arm64" : "amd64" }

    /// What the Windows this Mac runs is called.
    public var windowsName: String { self == .appleSilicon ? "Windows 11 for Arm" : "Windows 11 (64-bit, for Intel and AMD)" }
    public var proDownload: URL {
        URL(string: self == .appleSilicon ? "https://www.microsoft.com/software-download/windows11arm64"
                                          : "https://www.microsoft.com/software-download/windows11")!
    }

    /// Processors and memory for Windows that leave the Mac enough of both:
    /// at most 4 processors and 8 GB, at most half the Mac's memory (at
    /// least 4 GB, Windows 11's minimum), and one processor kept for the Mac.
    /// An 8 GB Mac giving Windows all 8 GB would swap until both crawl.
    public static func vmSize(memoryBytes: UInt64 = ProcessInfo.processInfo.physicalMemory,
                              processors: Int = ProcessInfo.processInfo.activeProcessorCount) -> (cpus: Int, memoryMiB: Int) {
        let half = Int(memoryBytes / 2 / 1_048_576)
        let cpus = max(2, min(4, processors - 1))
        // With the balloon, Windows starts at its most and gives memory back
        // when the Mac needs it (see Balloon).
        if Balloon.isUsed(on: host) { return (cpus, Balloon.maximumMiB) }
        return (cpus: cpus, memoryMiB: max(4096, min(8192, half)))
    }

    /// Whether the Mac can run virtual machines at full speed.
    public var hasHypervisor: Bool {
        var value: Int32 = 0
        var size = MemoryLayout<Int32>.size
        return sysctlbyname("kern.hv_support", &value, &size, nil, 0) == 0 && value == 1
    }
}
