import Foundation

/// The one RDP connection that all Windows apps share.
///
/// Desktop Windows allows a single active session, so a second connection
/// disconnects the first. Instead, FreeRDP runs once with `command-pipe`, which
/// makes it listen on a FIFO, and every app is sent to that FIFO as JSON.
public struct AppSession: Sendable {
    /// Private directory that holds only FreeRDP's FIFO and our lock.
    public let runtimeDirectory: URL
    public let logFile: URL
    /// Passes scripts and results between us and Windows, as \\tsclient\macwinboat.
    public let shareDirectory: URL
    public static let shareName = "macwinboat"

    public init(runtimeDirectory: URL = Paths.appSupport.appendingPathComponent("run", isDirectory: true),
                logFile: URL = Paths.appSupport.appendingPathComponent("session.log"),
                shareDirectory: URL = Paths.appSupport.appendingPathComponent("share", isDirectory: true)) {
        self.runtimeDirectory = runtimeDirectory
        self.logFile = logFile
        self.shareDirectory = shareDirectory
    }

    public enum Outcome: Sendable { case startedSession, joinedSession }

    /// Opens an app in the running session, starting the session if needed.
    public func open(_ rdp: RDPFile, password: String, client: String, timeout: TimeInterval = 45) throws -> Outcome {
        try FileManager.default.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Held until the app is handed over, so that two opens at once can't
        // each start a session or run their JSON messages together.
        let lock = Foundation.open(runtimeDirectory.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX) == 0 else { throw VM.VMError.failed("cannot lock \(runtimeDirectory.path)") }
        defer { close(lock) }

        // Also while a session runs, so that new items in the home folder show up.
        let shared = SharedFolder.chosen
        // Samba if this VM was started with it, or else the slower remote desktop way.
        var samba = VM().hasFileSharing && shared != nil
        if samba, let shared { try FileSharing().prepare(shared, username: rdp.username, password: password) }

        let outcome: Outcome
        let fifo: Int32
        let running = connectFIFO()
        if running == nil, samba { samba = FileSharing().answers() }
        let drive = samba ? nil : try shared?.prepare()
        if let running {
            (fifo, outcome) = (running, .joinedSession)
        } else {
            // Connecting takes seconds, but once it hung right after signing in.
            // A fresh connection gets past that, so try twice.
            fifo = try start(rdp, password: password, client: client, shared: shared, drive: drive, timeout: timeout)
                ?? start(rdp, password: password, client: client, shared: shared, drive: drive, timeout: timeout)
                ?? { throw VM.VMError.failed("Windows did not answer; see \(logFile.path)") }()
            outcome = .startedSession
            if samba { try connectMacDrive(username: rdp.username, through: fifo) }
        }
        defer { close(fifo) }

        let logged = logSize
        try Self.send(Self.launchMessage(for: rdp), to: fifo)
        // FreeRDP only logs a refused launch, so watch its log briefly. The
        // pause also keeps messages apart: one read is parsed as one message.
        for _ in 0..<10 {
            Thread.sleep(forTimeInterval: 0.1)
            if launchWasRefused(after: logged) {
                throw VM.VMError.failed("Windows refused to open \(rdp.program). Check the path, and answer any "
                    + "administrator prompt that is on screen, then try again.")
            }
        }
        return outcome
    }

    /// Gives the Mac folder its drive letter, without waiting for it.
    private func connectMacDrive(username: String, through fifo: Int32) throws {
        try FileSharing.mapScript.write(to: shareDirectory.appendingPathComponent("mac-drive.ps1"), atomically: true, encoding: .utf8)
        let powershell = RDPFile(
            username: username, program: #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#, name: "macWinBoat drive",
            arguments: #"-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \\tsclient\\#(Self.shareName)\mac-drive.ps1"#)
        try Self.send(Self.launchMessage(for: powershell), to: fifo)
        Thread.sleep(forTimeInterval: 0.5) // keeps it apart from the next message
    }

    var logSize: UInt64 {
        ((try? FileManager.default.attributesOfItem(atPath: logFile.path))?[.size] as? UInt64) ?? 0
    }

    func launchWasRefused(after offset: UInt64) -> Bool {
        guard let log = try? FileHandle(forReadingFrom: logFile) else { return false }
        defer { try? log.close() }
        guard (try? log.seek(toOffset: offset)) != nil, let new = try? log.readToEnd() else { return false }
        return String(decoding: new, as: UTF8.self).contains("RAIL exec error")
    }

    /// The JSON FreeRDP's launch FIFO expects for one app.
    static func launchMessage(for rdp: RDPFile) throws -> Data {
        try JSONSerialization.data(withJSONObject: [
            "flags": 0,
            "program": rdp.program,
            "workingdir": "",
            "arguments": rdp.arguments ?? "",
        ] as [String: Any], options: [.sortedKeys])
    }

    /// Opens the FIFO for writing. Nil when no FreeRDP is listening: a
    /// non-blocking open of a FIFO without a reader fails with ENXIO.
    func connectFIFO() -> Int32? {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: runtimeDirectory.path)) ?? []
        for name in names where name.hasPrefix("freerdp-rail-") && name.hasSuffix(".fifo") {
            let fd = Foundation.open(runtimeDirectory.appendingPathComponent(name).path,
                                     O_WRONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            if fd >= 0 { return fd }
        }
        return nil
    }

    static func send(_ message: Data, to fd: Int32) throws {
        // Writes up to PIPE_BUF are atomic, so FreeRDP never sees half of one.
        guard message.count <= Int(PIPE_BUF) else { throw VM.VMError.failed("the program path and arguments are too long") }
        let written = message.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == message.count else { throw VM.VMError.failed("could not reach the running session") }
    }

    /// Nil if Windows didn't answer in time; FreeRDP is stopped then.
    static func freeRDPConfig() throws -> URL {
        let home = Paths.appSupport.appendingPathComponent("freerdp-config", isDirectory: true)
        let folder = home.appendingPathComponent("freerdp", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data(#"{ "SDL_KeyModMask": ["KMOD_NONE"] }"#.utf8)
            .write(to: folder.appendingPathComponent("sdl-freerdp.json"), options: .atomic)
        return home
    }

    private func start(_ rdp: RDPFile, password: String, client: String, shared: SharedFolder?, drive: String?, timeout: TimeInterval) throws -> Int32? {
        try FileManager.default.createDirectory(at: shareDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // With DockBridge each Windows app has its own Dock icon, so the client has none.
        let bridge = DockBridge.library
        let bundle = AppBundle(name: "macWinBoat", hidden: bridge != nil)
        try bundle.write(executable: client, library: bridge)
        guard FileManager.default.createFile(atPath: logFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw VM.VMError.failed("cannot write \(logFile.path)")
        }
        let log = try FileHandle(forWritingTo: logFile)
        let p = Process()
        p.executableURL = bundle.executable
        p.arguments = rdp.sharedSessionArguments
            + ["/drive:\(Self.shareName),\(shareDirectory.path)"]
            + (drive.map { ["/drive:\(SharedFolder.shareName),\($0)"] } ?? [])
            + ["/from-stdin:force"]
        // FreeRDP puts its FIFO here.
        var environment = ProcessInfo.processInfo.environment
        environment["XDG_RUNTIME_DIR"] = runtimeDirectory.path
        // FreeRDP's own settings, apart from any FreeRDP the user has. They
        // turn off its hotkeys: they default to Right Shift plus a letter, so
        // typing a capital D with Right Shift disconnected (M minimized).
        if let config = try? Self.freeRDPConfig() { environment["XDG_CONFIG_HOME"] = config.path }
        // The client is copied into its own bundle, away from the app's
        // libraries, and FreeRDP loads its sound and other plug-ins by name.
        // Only as a fallback: before the system's own, it would replace macOS
        // libraries that have the same names, such as libz.
        if let libraries = Tools.libraryDirectory {
            environment["DYLD_FALLBACK_LIBRARY_PATH"] = libraries.path + ":/usr/local/lib:/usr/lib"
        }
        if bridge != nil {
            environment["DYLD_INSERT_LIBRARIES"] = bundle.library.path
            environment["SDL_MAC_BACKGROUND_APP"] = "1"
            if let shared, shared.isHome {
                environment["MWB_LINKS"] = shared.links.path
                environment["MWB_HOME"] = shared.home.path
            }
            environment["MWB_HELPER"] = Launchers().helper.executable.path
            environment["MWB_DOCK_DIRS"] = [Paths.launchersDirectory, DockBridge.extraAppsDirectory].map(\.path).joined(separator: ":")
        }
        p.environment = environment
        let stdin = Pipe()
        p.standardInput = stdin
        p.standardOutput = log
        p.standardError = log
        try p.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
        try stdin.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let fifo = connectFIFO() { return fifo }
            guard p.isRunning else { throw VM.VMError.failed("FreeRDP could not connect to Windows; see \(logFile.path)") }
            Thread.sleep(forTimeInterval: 0.2)
        }
        p.terminate()
        for _ in 0..<50 where p.isRunning { Thread.sleep(forTimeInterval: 0.1) }
        if p.isRunning { kill(p.processIdentifier, SIGKILL) }
        return nil
    }
}
