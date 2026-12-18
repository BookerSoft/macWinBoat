import Foundation

/// The one RDP connection that all Windows apps share.
///
/// Desktop Windows allows a single active session, so a second connection
/// disconnects the first. Instead, the first app starts FreeRDP with
/// `command-pipe`, which makes it listen on a FIFO, and later apps are sent to
/// that FIFO as JSON and open in the same connection.
public struct AppSession: Sendable {
    /// Private directory that holds only FreeRDP's FIFO and our lock.
    public let runtimeDirectory: URL
    public let logFile: URL

    public init(runtimeDirectory: URL = Paths.appSupport.appendingPathComponent("run", isDirectory: true),
                logFile: URL = Paths.appSupport.appendingPathComponent("session.log")) {
        self.runtimeDirectory = runtimeDirectory
        self.logFile = logFile
    }

    public enum Outcome: Sendable { case startedSession, joinedSession }

    /// Opens an app in the running session, or starts the session with it.
    public func open(_ rdp: RDPFile, password: String, client: String, timeout: TimeInterval = 90) throws -> Outcome {
        try FileManager.default.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        // Held until the app is handed over, so that two opens at once can't
        // each start a session or run their JSON messages together.
        let lock = Foundation.open(runtimeDirectory.appendingPathComponent("lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX) == 0 else { throw VM.VMError.failed("cannot lock \(runtimeDirectory.path)") }
        defer { close(lock) }

        if let fifo = connectFIFO() {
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
            return .joinedSession
        }
        try start(rdp, password: password, client: client, timeout: timeout)
        return .startedSession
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

    private func start(_ rdp: RDPFile, password: String, client: String, timeout: TimeInterval) throws {
        let bundle = AppBundle(name: "macWinBoat")
        try bundle.write(client: client)
        guard FileManager.default.createFile(atPath: logFile.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw VM.VMError.failed("cannot write \(logFile.path)")
        }
        let log = try FileHandle(forWritingTo: logFile)
        let p = Process()
        p.executableURL = bundle.executable
        p.arguments = rdp.freeRDPArguments(sharedSession: true) + ["/from-stdin:force"]
        // FreeRDP puts its FIFO here.
        p.environment = ProcessInfo.processInfo.environment.merging(["XDG_RUNTIME_DIR": runtimeDirectory.path]) { $1 }
        let stdin = Pipe()
        p.standardInput = stdin
        p.standardOutput = log
        p.standardError = log
        try p.run()
        try stdin.fileHandleForWriting.write(contentsOf: Data((password + "\n").utf8))
        try stdin.fileHandleForWriting.close()

        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let fifo = connectFIFO() { close(fifo); return }
            guard p.isRunning else { throw VM.VMError.failed("FreeRDP could not connect to Windows; see \(logFile.path)") }
            Thread.sleep(forTimeInterval: 0.2)
        }
        p.terminate()
        throw VM.VMError.failed("Windows did not answer within \(Int(timeout)) seconds; see \(logFile.path)")
    }
}
