import Foundation

/// Everything needed to build the QEMU command line for the Windows 11 VM.
public struct QEMUConfig: Sendable, Equatable {
    public var qemuBinary: String
    /// Arm Windows on Apple silicon, Intel Windows on Intel Macs.
    public var platform: Platform
    /// `hvf` is the Mac's hypervisor; `tcg` emulates, slowly (tests only).
    public var accelerator: String
    /// Read-only UEFI code image shipped with QEMU (edk2-aarch64-code.fd).
    public var firmwareCode: String
    /// Writable per-VM copy of the UEFI variable store.
    public var firmwareVars: String
    public var diskImage: String
    public var installISO: String?
    /// Small ISO holding autounattend.xml and the virtio drivers (see Unattend.swift).
    public var answerISO: String?
    /// Unix socket of a running `swtpm`, if a TPM is attached.
    public var tpmSocket: String?
    public var cpus: Int
    public var memoryMiB: Int
    /// Host port that forwards to the guest's RDP port. Bound to 127.0.0.1 only.
    public var rdpHostPort: Int
    /// Host port for the guest agent (see docs/ARCHITECTURE.md).
    public var agentHostPort: Int
    public var headless: Bool
    /// QMP control socket, used to send keys, take screenshots and power off.
    public var qmpSocket: String?
    /// When set, QEMU detaches and writes its pid here.
    public var pidFile: String?
    /// Extra option for the user network, see `FileSharing.forwarding`.
    public var fileSharing: String?
    /// Adds a memory balloon, so Windows can hand memory back (see Balloon).
    public var balloon = false

    public init(
        qemuBinary: String = "qemu-system-aarch64",
        platform: Platform = .appleSilicon,
        accelerator: String = "hvf",
        firmwareCode: String,
        firmwareVars: String,
        diskImage: String,
        installISO: String? = nil,
        answerISO: String? = nil,
        tpmSocket: String? = nil,
        cpus: Int = 4,
        memoryMiB: Int = 8192,
        rdpHostPort: Int = 13389,
        agentHostPort: Int = 17148,
        headless: Bool = true,
        qmpSocket: String? = nil,
        pidFile: String? = nil,
        fileSharing: String? = nil
    ) {
        self.qemuBinary = qemuBinary
        self.platform = platform
        self.accelerator = accelerator
        self.firmwareCode = firmwareCode
        self.firmwareVars = firmwareVars
        self.diskImage = diskImage
        self.installISO = installISO
        self.answerISO = answerISO
        self.tpmSocket = tpmSocket
        self.cpus = cpus
        self.memoryMiB = memoryMiB
        self.rdpHostPort = rdpHostPort
        self.agentHostPort = agentHostPort
        self.headless = headless
        self.qmpSocket = qmpSocket
        self.pidFile = pidFile
        self.fileSharing = fileSharing
    }

    /// The Mac's own processor under the hypervisor on Apple silicon. On Intel,
    /// Windows blue-screens (IRQL_NOT_LESS_OR_EQUAL) with the Mac's processor
    /// passed through (`host`) under the hypervisor, but runs with a named
    /// model (utmapp/UTM#2368). Skylake-Client-v4 fits Intel Macs from 2015
    /// on (the hypervisor drops what a Mac lacks), and hides RDTSCP, which the
    /// hypervisor can't pass through, and VMX, so Windows doesn't try to run
    /// its own hypervisor inside the VM.
    var cpuModel: String {
        switch (platform, accelerator == "hvf") {
        case (.appleSilicon, true): "host"
        case (.appleSilicon, false): "max"
        case (.intel, _): "Skylake-Client-v4,-rdtscp,-vmx"
        }
    }

    /// The arguments after the QEMU binary.
    public var arguments: [String] {
        var args: [String] = [
            "-name", "macwinboat",
            // virt is QEMU's Arm board; q35 a modern Intel PC.
            "-machine", platform == .appleSilicon ? "virt,highmem=on" : "q35",
            "-accel", accelerator,
            "-cpu", cpuModel,
            "-smp", String(cpus),
            "-m", String(memoryMiB),
            // Windows reads the hardware clock as local time.
            "-rtc", "base=localtime",
            "-drive", "if=pflash,format=raw,readonly=on,file=\(firmwareCode)",
            "-drive", "if=pflash,format=raw,file=\(firmwareVars)",
            "-device", "qemu-xhci,id=xhci",
            "-device", "usb-kbd,bus=xhci.0",
            "-device", "usb-tablet,bus=xhci.0",
            // Boot disk. NVMe works with Windows' in-box drivers, so the
            // installer sees it without loading virtio drivers first.
            // Trim is ignored: QEMU 11.0.0 crashed in its NVMe trim code
            // (nvme_dsm_md_cb) while the Mac's disk was busy. Ignored requests
            // finish at once. The price is that the image never shrinks.
            "-drive", "if=none,id=disk0,format=qcow2,file=\(diskImage),discard=ignore",
            "-device", "nvme,drive=disk0,serial=macwinboat0,bootindex=0",
            "-netdev", "user,id=net0,"
                + "hostfwd=tcp:127.0.0.1:\(rdpHostPort)-:3389,"
                + "hostfwd=tcp:127.0.0.1:\(agentHostPort)-:7148"
                + (fileSharing.map { "," + $0 } ?? ""),
        ]
        if balloon {
            args += ["-device", "virtio-balloon-pci,id=balloon0"]
        }
        if platform == .appleSilicon {
            // e1000-class NICs have no in-box Arm driver; virtio-net needs the
            // virtio-win driver, which the unattended install adds at first logon.
            args += ["-device", "virtio-net-pci,netdev=net0", "-device", "ramfb"]
        } else {
            // Intel Windows has drivers for this network card and screen built in.
            // No network-boot ROM: it only delays reaching the Windows disc.
            args += ["-device", "e1000e,netdev=net0,romfile=", "-device", "VGA"]
        }

        var usbStorageIndex = 0
        for iso in [installISO, answerISO].compactMap({ $0 }) {
            let id = "cd\(usbStorageIndex)"
            // Arm's virt board has no SATA, so discs go on USB there. On a
            // PC, emulated USB storage is far slower than q35's built-in SATA.
            let device = platform == .appleSilicon
                ? "usb-storage,drive=\(id),bus=xhci.0,bootindex=\(usbStorageIndex + 1)"
                : "ide-cd,drive=\(id),bus=ide.\(usbStorageIndex),bootindex=\(usbStorageIndex + 1)"
            args += [
                "-drive", "if=none,id=\(id),media=cdrom,readonly=on,file=\(iso)",
                "-device", device,
            ]
            usbStorageIndex += 1
        }

        if let tpmSocket {
            args += [
                "-chardev", "socket,id=chrtpm,path=\(tpmSocket)",
                "-tpmdev", "emulator,id=tpm0,chardev=chrtpm",
                "-device", platform == .appleSilicon ? "tpm-tis-device,tpmdev=tpm0" : "tpm-tis,tpmdev=tpm0",
            ]
        }

        if let qmpSocket {
            args += ["-qmp", "unix:\(qmpSocket),server=on,wait=off"]
        }
        if headless {
            args += ["-display", "none", "-monitor", "none", "-serial", "none"]
        } else {
            // A Mac window showing the VM's screen, with keyboard and mouse.
            args += ["-display", "cocoa,zoom-to-fit=on", "-monitor", "none", "-serial", "none"]
        }
        if let pidFile {
            // A window can't survive -daemonize (QEMU forks after starting
            // AppKit and crashes), so VM.start detaches that QEMU itself.
            args += ["-pidfile", pidFile] + (headless ? ["-daemonize"] : [])
        }
        return args
    }

    /// A copy-pasteable shell command.
    public var shellCommand: String {
        // One "-flag value" pair per line.
        var lines = [shellQuote(qemuBinary)]
        for arg in arguments.map(shellQuote) {
            if arg.hasPrefix("-") || lines.count == 1 { lines.append(arg) }
            else { lines[lines.count - 1] += " " + arg }
        }
        return lines.joined(separator: " \\\n  ")
    }
}

public func shellQuote(_ s: String) -> String {
    let safe = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_./=:,@+%"))
    if !s.isEmpty, s.unicodeScalars.allSatisfy(safe.contains) { return s }
    return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
