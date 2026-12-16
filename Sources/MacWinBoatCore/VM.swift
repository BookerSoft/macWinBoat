import Foundation

/// The Windows VM on disk: creates it, starts and stops QEMU and swtpm.
public struct VM {
    public struct Credentials: Codable, Sendable {
        public var username: String
        public var password: String
    }

    public enum VMError: Error, CustomStringConvertible {
        case missing(String), failed(String)
        public var description: String {
            switch self {
            case .missing(let s): "missing: \(s)"
            case .failed(let s): s
            }
        }
    }

    public let directory: URL
    public var qemuBinary = "/opt/homebrew/bin/qemu-system-aarch64"
    public var qemuImg = "/opt/homebrew/bin/qemu-img"
    public var swtpm = "/opt/homebrew/bin/swtpm"
    public var diskSizeGB = 64

    public init(directory: URL = Paths.vmDirectory) { self.directory = directory }

    func file(_ name: String) -> URL { directory.appendingPathComponent(name) }
    public var diskImage: URL { file("windows.qcow2") }
    public var efiVars: URL { file("efi-vars.fd") }
    public var answerISO: URL { file("answer.iso") }
    public var credentialsFile: URL { file("credentials.json") }
    public var qmpSocket: URL { file("qmp.sock") }
    public var qemuPidFile: URL { file("qemu.pid") }
    public var tpmDirectory: URL { file("tpm") }
    public var tpmSocket: URL { file("tpm.sock") }
    public var tpmPidFile: URL { file("swtpm.pid") }
    public var logFile: URL { file("qemu.log") }

    public var exists: Bool { FileManager.default.fileExists(atPath: diskImage.path) }

    public func loadCredentials() throws -> Credentials {
        guard let data = try? Data(contentsOf: credentialsFile) else {
            throw VMError.missing(credentialsFile.path)
        }
        return try JSONDecoder().decode(Credentials.self, from: data)
    }

    /// Creates the disk, firmware variables, credentials and answer ISO.
    /// `driversSource` is a mounted virtio-win ISO; its Arm64 Windows 11 drivers
    /// are copied onto the answer ISO.
    public func create(username: String, edition: Unattend.Edition, driversSource: URL,
                       firmwareVarsTemplate: String) throws {
        let fm = FileManager.default
        guard !exists else { throw VMError.failed("a VM already exists at \(directory.path)") }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: tpmDirectory, withIntermediateDirectories: true)

        // Credentials, readable only by this user.
        let creds = Credentials(username: username, password: randomPassword())
        try JSONEncoder().encode(creds).write(to: credentialsFile, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credentialsFile.path)

        // UEFI variable store, a writable copy of QEMU's template.
        if fm.fileExists(atPath: efiVars.path) { try fm.removeItem(at: efiVars) }
        try fm.copyItem(atPath: firmwareVarsTemplate, toPath: efiVars.path)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: efiVars.path)

        try run(qemuImg, ["create", "-q", "-f", "qcow2", diskImage.path, "\(diskSizeGB)G"])

        try writeAnswerISO(credentials: creds, edition: edition, driversSource: driversSource)
    }

    /// Answer ISO: autounattend.xml, a marker file, and Arm64 drivers.
    public func writeAnswerISO(credentials creds: Credentials, edition: Unattend.Edition, driversSource: URL) throws {
        let fm = FileManager.default
        let staging = fm.temporaryDirectory.appendingPathComponent("macwinboat-answer-\(UUID().uuidString)")
        defer { try? fm.removeItem(at: staging) }
        let drivers = staging.appendingPathComponent(Unattend.driverFolder)
        try fm.createDirectory(at: drivers, withIntermediateDirectories: true)
        let unattend = Unattend(username: creds.username, password: creds.password,
                                timeZone: TimeZone.current.windowsName ?? "UTC", edition: edition)
        try unattend.xml.write(to: staging.appendingPathComponent("autounattend.xml"), atomically: true, encoding: .utf8)
        try "macWinBoat answer disk\r\n".write(to: staging.appendingPathComponent(Unattend.markerFile), atomically: true, encoding: .utf8)
        var copied = 0
        for name in ["NetKVM", "vioserial", "Balloon", "viorng", "vioinput"] {
            let src = driversSource.appendingPathComponent("\(name)/w11/ARM64")
            guard fm.fileExists(atPath: src.path) else { continue }
            try fm.copyItem(at: src, to: drivers.appendingPathComponent(name))
            copied += 1
        }
        guard copied > 0 else { throw VMError.missing("Arm64 drivers under \(driversSource.path)") }
        if fm.fileExists(atPath: answerISO.path) { try fm.removeItem(at: answerISO) }
        try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet",
                                     "-default-volume-name", "MWBANSWER",
                                     "-o", answerISO.path, staging.path])
    }

    public func qemuConfig(installISO: String?, firmwareCode: String, headless: Bool = true) -> QEMUConfig {
        QEMUConfig(
            qemuBinary: qemuBinary,
            firmwareCode: firmwareCode,
            firmwareVars: efiVars.path,
            diskImage: diskImage.path,
            installISO: installISO,
            answerISO: installISO == nil ? nil : answerISO.path,
            tpmSocket: tpmSocket.path,
            headless: headless,
            qmpSocket: qmpSocket.path,
            pidFile: qemuPidFile.path
        )
    }

    public var isRunning: Bool { pid(from: qemuPidFile).map(processAlive) ?? false }

    /// Starts swtpm and QEMU in the background.
    public func start(installISO: String?, firmwareCode: String, headless: Bool = true) throws {
        guard exists else { throw VMError.missing("VM disk; run `macwinboat create` first") }
        guard !isRunning else { throw VMError.failed("the VM is already running") }
        let fm = FileManager.default
        for stale in [qmpSocket, tpmSocket] where fm.fileExists(atPath: stale.path) {
            try? fm.removeItem(at: stale)
        }
        if !(pid(from: tpmPidFile).map(processAlive) ?? false) {
            try run(swtpm, ["socket", "--tpm2",
                            "--tpmstate", "dir=\(tpmDirectory.path)",
                            "--ctrl", "type=unixio,path=\(tpmSocket.path)",
                            "--pid", "file=\(tpmPidFile.path)",
                            "--terminate", "--daemon"])
        }
        let config = qemuConfig(installISO: installISO, firmwareCode: firmwareCode, headless: headless)
        try run(config.qemuBinary, config.arguments + ["-D", logFile.path])
    }

    /// Asks Windows to shut down (ACPI power button), or kills QEMU if `force`.
    public func stop(force: Bool = false) throws {
        guard let pid = pid(from: qemuPidFile), processAlive(pid) else { return }
        if force {
            kill(pid, SIGTERM)
        } else {
            try QMPClient(socketPath: qmpSocket.path).execute("system_powerdown")
        }
    }

    public func qmp() throws -> QMPClient { try QMPClient(socketPath: qmpSocket.path) }

    func pid(from url: URL) -> pid_t? {
        (try? String(contentsOf: url, encoding: .utf8))
            .flatMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    }

    func processAlive(_ pid: pid_t) -> Bool { kill(pid, 0) == 0 }

    func run(_ tool: String, _ args: [String]) throws {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: tool)
        p.arguments = args
        let err = Pipe()
        p.standardError = err
        try p.run()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            let msg = String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
            throw VMError.failed("\(URL(fileURLWithPath: tool).lastPathComponent) failed: \(msg)")
        }
    }
}

extension TimeZone {
    /// Windows time zone name for common zones; nil falls back to UTC.
    var windowsName: String? {
        let map = [
            "America/Los_Angeles": "Pacific Standard Time",
            "America/Denver": "Mountain Standard Time",
            "America/Phoenix": "US Mountain Standard Time",
            "America/Chicago": "Central Standard Time",
            "America/New_York": "Eastern Standard Time",
            "America/Detroit": "Eastern Standard Time",
            "America/Anchorage": "Alaskan Standard Time",
            "Pacific/Honolulu": "Hawaiian Standard Time",
            "Europe/London": "GMT Standard Time",
            "Europe/Berlin": "W. Europe Standard Time",
            "Europe/Paris": "Romance Standard Time",
            "UTC": "UTC",
        ]
        return map[identifier]
    }
}
