import CoreGraphics
import Foundation
import ImageIO

/// The Windows VM on disk: creates it, starts and stops QEMU and swtpm.
public struct VM: Sendable {
    public struct Credentials: Codable, Sendable {
        public var username: String
        public var password: String
        /// The password is the Mac's, kept in the Keychain (`password` is empty).
        public var inKeychain: Bool?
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
    public var qemuBinary = Tools.qemu
    public var qemuImg = Tools.qemuImg
    public var swtpm = Tools.swtpm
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

    /// Whether Windows has been copied onto the disk yet (an empty disk is under 1 MB).
    public var hasWindows: Bool {
        ((try? FileManager.default.attributesOfItem(atPath: diskImage.path))?[.size] as? UInt64 ?? 0) > 1_000_000_000
    }

    /// The last lines QEMU and macWinBoat wrote to qemu.log.
    public func logTail(_ lines: Int = 8) -> String {
        let text = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").suffix(lines).joined(separator: "\n")
    }

    public func loadCredentials() throws -> Credentials {
        guard let data = try? Data(contentsOf: credentialsFile) else {
            throw VMError.missing(credentialsFile.path)
        }
        var creds = try JSONDecoder().decode(Credentials.self, from: data)
        if creds.inKeychain == true { creds.password = try Secrets.load(for: directory.path) }
        return creds
    }

    /// Creates the disk, firmware variables, credentials and answer ISO.
    /// `driversSource` is a mounted virtio-win ISO; its Arm64 Windows 11 drivers
    /// are copied onto the answer ISO.
    /// `password` is the Mac's password to use for Windows too; without one,
    /// Windows gets a random password.
    public func create(username: String, password: String? = nil, edition: Unattend.Edition, driversSource: URL,
                       firmwareVarsTemplate: String) throws {
        let fm = FileManager.default
        guard !exists else { throw VMError.failed("a VM already exists at \(directory.path)") }
        try fm.createDirectory(at: directory, withIntermediateDirectories: true)
        try fm.createDirectory(at: tpmDirectory, withIntermediateDirectories: true)

        // Credentials, readable only by this user.
        let creds = Credentials(username: username, password: password ?? randomPassword())
        var saved = creds
        if let password {
            try Secrets.save(password, for: directory.path)
            saved.password = ""
            saved.inKeychain = true
        }
        try JSONEncoder().encode(saved).write(to: credentialsFile, options: .atomic)
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: credentialsFile.path)

        // UEFI variable store, a writable copy of QEMU's template.
        if fm.fileExists(atPath: efiVars.path) { try fm.removeItem(at: efiVars) }
        try fm.copyItem(atPath: firmwareVarsTemplate, toPath: efiVars.path)
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: efiVars.path)

        // A half-made VM would look like an installed one.
        var complete = false
        defer { if !complete { try? fm.removeItem(at: diskImage) } }
        try run(qemuImg, ["create", "-q", "-f", "qcow2", diskImage.path, "\(diskSizeGB)G"])

        try writeAnswerISO(credentials: creds, edition: edition, driversSource: driversSource)
        complete = true
    }

    /// Exists from the start of an installation until Windows has been reached
    /// for the first time, so that setup can pick up where it was.
    public var installMarker: URL { file("installing") }
    public var isInstalling: Bool { FileManager.default.fileExists(atPath: installMarker.path) }

    /// Deletes an installation that never finished, so that it can start over.
    /// Refuses when there is no installation marker: then it is someone's Windows.
    public func discardUnfinishedInstall() throws {
        guard isInstalling else { throw VMError.failed("Windows is already installed here; it was not deleted") }
        try stop(force: true)
        for _ in 0..<100 where isRunning { Thread.sleep(forTimeInterval: 0.1) }
        guard !isRunning else { throw VMError.failed("the installer could not be stopped") }
        if exists { try FileManager.default.removeItem(at: diskImage) }
        try FileManager.default.removeItem(at: installMarker)
    }

    /// Boots the Windows installer, which runs by itself and powers the VM off.
    public func startInstaller(iso: String, headless: Bool = true) throws {
        try start(installISO: iso, firmwareCode: Self.firmwareCode, headless: headless)
        // The disc waits a few seconds for "Press any key to boot from CD or
        // DVD", and an Intel PC gets there later than an Arm one. An arrow key
        // answers it and, unlike Enter, can't press Setup's Cancel button.
        // Stop once Setup's colourful screen shows, or after 90 seconds.
        let qmp = try qmp()
        let shot = FileManager.default.temporaryDirectory.appendingPathComponent("macwinboat-boot-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: shot) }
        for second in 0..<90 {
            try? qmp.sendKey("down")
            Thread.sleep(forTimeInterval: 1)
            if second >= 5, second % 3 == 0, (try? qmp.screenshot(to: shot.path)) != nil,
               Self.brightShare(of: shot) > 0.3 { return }
        }
    }

    /// How much of a screenshot is not near-black, from 0 to 1. The disc's
    /// "Press any key" prompt is white text on black: well under 0.3.
    static func brightShare(of png: URL) -> Double {
        guard let source = CGImageSourceCreateWithURL(png as CFURL, nil),
              let image = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return 0 }
        let (w, h) = (64, 48)
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let context = CGContext(data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return 0 }
        context.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var bright = 0
        // Setup's background is dark purple, so count anything not near-black.
        for i in stride(from: 0, to: pixels.count, by: 4) where Int(pixels[i]) + Int(pixels[i + 1]) + Int(pixels[i + 2]) > 60 {
            bright += 1
        }
        return Double(bright) / Double(w * h)
    }

    /// Answer ISO: autounattend.xml, a marker file, and the virtio drivers.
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
            let src = driversSource.appendingPathComponent("\(name)/w11/\(Platform.host.driverFolder)")
            guard fm.fileExists(atPath: src.path) else { continue }
            try fm.copyItem(at: src, to: drivers.appendingPathComponent(name))
            copied += 1
        }
        guard copied > 0 else { throw VMError.missing("\(Platform.host.driverFolder) drivers under \(driversSource.path)") }
        if fm.fileExists(atPath: answerISO.path) { try fm.removeItem(at: answerISO) }
        try run("/usr/bin/hdiutil", ["makehybrid", "-quiet", "-iso", "-joliet",
                                     "-default-volume-name", "MWBANSWER",
                                     "-o", answerISO.path, staging.path])
    }

    public func qemuConfig(installISO: String?, firmwareCode: String, headless: Bool = true) -> QEMUConfig {
        var config = QEMUConfig(
            qemuBinary: qemuBinary,
            platform: .host,
            firmwareCode: firmwareCode,
            firmwareVars: efiVars.path,
            diskImage: diskImage.path,
            installISO: installISO,
            answerISO: installISO == nil ? nil : answerISO.path,
            tpmSocket: tpmSocket.path,
            cpus: Platform.vmSize().cpus,
            memoryMiB: Platform.vmSize().memoryMiB,
            headless: headless,
            qmpSocket: qmpSocket.path,
            pidFile: qemuPidFile.path,
            fileSharing: FileSharing().forwarding
        )
        config.balloon = Balloon.isUsed()
        return config
    }

    /// Exists if the running QEMU can pass Windows' file requests to Samba.
    var fileSharingMarker: URL { file("file-sharing") }
    public var hasFileSharing: Bool {
        isRunning && FileManager.default.fileExists(atPath: fileSharingMarker.path) && FileSharing().isInstalled
    }

    public var isRunning: Bool { livePid(from: qemuPidFile, of: qemuBinary) != nil }

    /// QEMU's UEFI image, from wherever Homebrew put it.
    public static var firmwareCode: String {
        Paths.firmwareCode(forQEMUAt: Tools.qemu)
            ?? "\(Platform.host.homebrew)/share/qemu/\(Platform.host.firmwareCodeName)"
    }

    /// The empty UEFI settings store that each new VM starts from.
    public static var firmwareVarsTemplate: String {
        URL(fileURLWithPath: firmwareCode).deletingLastPathComponent()
            .appendingPathComponent(Platform.host.firmwareVarsName).path
    }

    /// Starts the installed Windows in the background.
    public func startInstalled() throws {
        try start(installISO: nil, firmwareCode: Self.firmwareCode)
    }

    /// Starts swtpm and QEMU in the background.
    public func start(installISO: String?, firmwareCode: String, headless: Bool = true) throws {
        guard exists else { throw VMError.missing("VM disk; run `macwinboat create` first") }
        guard !isRunning else { throw VMError.failed("the VM is already running") }
        let fm = FileManager.default
        for stale in [qmpSocket, tpmSocket, fileSharingMarker] where fm.fileExists(atPath: stale.path) {
            try? fm.removeItem(at: stale)
        }
        if livePid(from: tpmPidFile, of: swtpm) == nil {
            try run(swtpm, ["socket", "--tpm2",
                            "--tpmstate", "dir=\(tpmDirectory.path)",
                            "--ctrl", "type=unixio,path=\(tpmSocket.path)",
                            "--pid", "file=\(tpmPidFile.path)",
                            "--terminate", "--daemon"])
        }
        let config = qemuConfig(installISO: installISO, firmwareCode: firmwareCode, headless: headless)
        // Started by macWinBoat rather than -daemonize, so QEMU's error
        // messages keep going to the log (stderr) and its end is recorded.
        let arguments = config.arguments.filter { $0 != "-daemonize" }
        note("QEMU starting: \(([config.qemuBinary] + arguments).map(shellQuote).joined(separator: " "))")
        try spawnDetached(config.qemuBinary, arguments)
        if config.fileSharing != nil { try Data().write(to: fileSharingMarker) }
        try checkAccelerated()
    }

    /// Makes sure Windows runs on the Mac's hypervisor, not in QEMU's much
    /// slower emulation, and that QEMU answers at all. Stops it otherwise.
    func checkAccelerated() throws {
        var answer: [String: Any]?
        for _ in 0..<20 where answer == nil {
            do {
                answer = try qmp().execute("query-accelerators") as? [String: Any]
            } catch QMPClient.QMPError.qemu(let message) where message.contains("not been found") {
                // QEMU before 10.1 can't say. It was started with only
                // -accel hvf and would have refused to start without it.
                answer = ["enabled": "hvf"]
            } catch {}
            if answer == nil { Thread.sleep(forTimeInterval: 0.5) }
        }
        guard let answer else {
            try? stop(force: true)
            throw VMError.failed("QEMU started but doesn't respond, so it was stopped. Run `macWinBoat diagnose` and send the result.")
        }
        guard answer["enabled"] as? String == "hvf" else {
            try? stop(force: true)
            throw VMError.failed("QEMU isn't using the Mac's hypervisor (it uses \(answer["enabled"] ?? "?")), so Windows would be far too slow. It was stopped.")
        }
    }

    /// Asks Windows to shut down (ACPI power button), or kills QEMU if `force`.
    public func stop(force: Bool = false) throws {
        guard let pid = livePid(from: qemuPidFile, of: qemuBinary) else { return }
        if force {
            // QEMU with a window ignores SIGTERM; asking it to quit works for both.
            if (try? qmp().execute("quit")) == nil { kill(pid, SIGTERM) }
        } else {
            try QMPClient(socketPath: qmpSocket.path).execute("system_powerdown")
        }
    }

    /// Starts a program in its own session, so it outlives macWinBoat, and
    /// collects it when it ends (otherwise it would linger and still look running).
    func spawnDetached(_ tool: String, _ args: [String]) throws {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, logFile.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var argv: [UnsafeMutablePointer<CChar>?] = ([tool] + args).map { strdup($0) }
        argv.append(nil)
        defer { for argument in argv { free(argument) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, tool, &actions, &attributes, argv, environ)
        guard result == 0 else { throw VMError.failed("\(URL(fileURLWithPath: tool).lastPathComponent) failed to start: \(String(cString: strerror(result)))") }
        let child = pid
        Thread.detachNewThread { [self] in
            // Say in the log how QEMU ended: a crash leaves no message of its own.
            var status: Int32 = 0
            guard waitpid(child, &status, 0) == child else { return }
            let signal = status & 0x7f, code = (status >> 8) & 0xff
            note(signal == 0 ? "QEMU exited with status \(code)"
                 : "QEMU was killed by signal \(signal) (\(String(cString: strsignal(signal))))\(signal == SIGKILL ? "; macOS may have stopped it, see Console" : "")")
        }
        // Wait for its pid file, as -daemonize would.
        for _ in 0..<40 where livePid(from: qemuPidFile, of: tool) == nil {
            if kill(child, 0) != 0 {
                let log = (try? String(contentsOf: logFile, encoding: .utf8)) ?? ""
                throw VMError.failed("QEMU stopped at once: \(log.suffix(500))")
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    /// Adds a dated line to qemu.log.
    func note(_ line: String) {
        let text = "[\(ISO8601DateFormatter().string(from: Date()))] macWinBoat: \(line)\n"
        if let handle = FileHandle(forWritingAtPath: logFile.path) {
            handle.seekToEndOfFile(); handle.write(Data(text.utf8)); try? handle.close()
        } else {
            try? Data(text.utf8).write(to: logFile)
        }
    }

    public func qmp() throws -> QMPClient { try QMPClient(socketPath: qmpSocket.path) }

    /// The pid in a pid file, if that process is alive and still runs `tool`.
    /// After a crash or a Mac restart the file can name an unrelated process.
    func livePid(from url: URL, of tool: String) -> pid_t? {
        guard let text = try? String(contentsOf: url, encoding: .utf8),
              let pid = pid_t(text.trimmingCharacters(in: .whitespacesAndNewlines)) else { return nil }
        var path = [UInt8](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let length = proc_pidpath(pid, &path, UInt32(path.count))
        guard length > 0 else { return nil }
        let running = URL(fileURLWithPath: String(decoding: path[0..<Int(length)], as: UTF8.self)).lastPathComponent
        return running == URL(fileURLWithPath: tool).lastPathComponent ? pid : nil
    }

    public func run(_ tool: String, _ args: [String]) throws {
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
