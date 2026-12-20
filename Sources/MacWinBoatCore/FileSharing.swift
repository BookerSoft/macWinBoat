import CryptoKit
import Foundation

/// Serves the chosen Mac folder to Windows with Samba, as \\10.0.2.4\Mac.
///
/// Remote desktop can share folders too, but Windows sends those files in
/// 1600-byte pieces, which made saving slow. Samba listens nowhere on the Mac:
/// QEMU starts one for each connection Windows makes to 10.0.2.4, an address
/// that only exists inside the VM's private network.
///
/// What Windows may not see is blocked by a macOS sandbox around Samba, so it
/// doesn't depend on Samba's own settings.
public struct FileSharing: Sendable {
    public static let address = "10.0.2.4"
    public static var remotePath: String { "\\\\\(address)\\\(SharedFolder.shareName)" }

    public let directory: URL
    /// Samba's own files, such as the password hash. Outside the home folder:
    /// inside it, the sandbox would have to let Samba, and so Windows, at them.
    public let state: URL
    public var smbd = Tools.smbd
    public var pdbedit = Tools.pdbedit

    public init(directory: URL = Paths.appSupport.appendingPathComponent("smb", isDirectory: true),
                state: URL = FileSharing.defaultState) {
        self.directory = directory
        self.state = state
    }

    /// In this user's private cache folder under /private/var/folders.
    public static var defaultState: URL {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX))
        let length = confstr(_CS_DARWIN_USER_CACHE_DIR, &buffer, buffer.count)
        let cache = length > 1 ? String(decoding: buffer[..<(length - 1)], as: UTF8.self) : NSTemporaryDirectory()
        return URL(fileURLWithPath: "/private" + cache, isDirectory: true).appendingPathComponent("com.macwinboat.smb", isDirectory: true)
    }

    var config: URL { directory.appendingPathComponent("smb.conf") }
    var sandbox: URL { directory.appendingPathComponent("sandbox.sb") }
    var userMap: URL { state.appendingPathComponent("users.map") }

    public var isInstalled: Bool {
        [smbd, pdbedit].allSatisfy(FileManager.default.isExecutableFile(atPath:))
    }

    /// What QEMU runs for each connection. Without the files it names, it
    /// fails, so nothing is shared until `prepare` has run.
    var command: String {
        func quote(_ path: String) -> String { "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'" }
        return "/usr/bin/sandbox-exec -f \(quote(sandbox.path)) \(quote(smbd)) -s \(quote(config.path))"
    }

    /// The addition to QEMU's user network, or nil without Samba.
    public var forwarding: String? {
        // A comma ends a QEMU option unless doubled.
        // Samba's program name is in this command, and stays the same when an
        // update moves Samba, so `disconnect` can find the processes.
        isInstalled ? "guestfwd=tcp:\(Self.address):445-cmd:" + command.replacingOccurrences(of: ",", with: ",,") : nil
    }

    /// Writes the configuration for `folder`. Windows signs in by itself with
    /// the name and password of its own account.
    public func prepare(_ folder: SharedFolder, username: String, password: String, macUser: String = NSUserName()) throws {
        if let problem = folder.problem { throw VM.VMError.failed("cannot share the Mac folder: \(problem)") }
        let paths = [directory.path, state.path, folder.folder.path]
        guard !paths.contains(where: { $0.contains(where: \.isNewline) || $0.contains("%") || $0.contains("\"") }) else {
            throw VM.VMError.failed("cannot share \(folder.folder.path): its name has a character Samba can't use")
        }
        let fm = FileManager.default
        for directory in [directory, state] {
            try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            try fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: directory.path)
        }
        try update(sandbox, with: Self.sandboxProfile(for: folder, config: config))
        try update(userMap, with: "\(macUser) = \(username)\n")
        try update(config, with: configuration(path: folder.folder.path, macUser: macUser))
        try setPassword(password, macUser: macUser)
    }

    /// Starts Samba as QEMU would and says whether it answers. Windows only
    /// shows an empty place where the folder should be when it doesn't.
    public func answers() -> Bool {
        guard let pair = Self.connectedPair() else { return false }
        defer { close(pair[0]) }
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_adddup2(&actions, pair[1], 0)
        posix_spawn_file_actions_adddup2(&actions, pair[1], 1)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Samba signals its whole process group when it ends.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        let arguments: [String] = ["/usr/bin/sandbox-exec", "-f", sandbox.path, smbd, "-s", config.path]
        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) }
        argv.append(nil)
        defer { for argument in argv { free(argument) } }
        var pid: pid_t = 0
        let spawned = posix_spawn(&pid, "/usr/bin/sandbox-exec", &actions, &attributes, argv, nil)
        close(pair[1])
        guard spawned == 0 else { return false }
        defer {
            kill(pid, SIGKILL)
            waitpid(pid, nil, 0)
        }
        var on: Int32 = 1
        setsockopt(pair[0], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var limit = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(pair[0], SOL_SOCKET, SO_RCVTIMEO, &limit, socklen_t(MemoryLayout<timeval>.size))
        // An SMB2 NEGOTIATE request offering SMB 3.0.2.
        var message = [UInt8](repeating: 0, count: 64 + 38)
        message.replaceSubrange(0..<5, with: [0xFE, 0x53, 0x4D, 0x42, 64]) // header
        message[14] = 1 // credits
        message[64] = 36 // negotiate, with one dialect and signing enabled
        message[66] = 1
        message[68] = 1
        message.replaceSubrange(100..<102, with: [0x02, 0x03])
        let packet: [UInt8] = [0, 0, 0, UInt8(message.count)] + message
        guard write(pair[0], packet, packet.count) == packet.count else { return false }
        var reply = [UInt8](repeating: 0, count: 8)
        return recv(pair[0], &reply, 8, MSG_WAITALL) == 8 && Array(reply[4..<8]) == [0xFE, 0x53, 0x4D, 0x42]
    }

    /// Two ends of one local TCP connection, which is what QEMU gives Samba;
    /// it refuses other kinds of sockets.
    private static func connectedPair() -> [Int32]? {
        let listener = socket(AF_INET, SOCK_STREAM, 0), client = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(listener) }
        var address = sockaddr_in()
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = UInt32(0x7F00_0001).bigEndian
        var size = socklen_t(MemoryLayout<sockaddr_in>.size)
        let connected = withUnsafeMutablePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(listener, $0, size) == 0 && listen(listener, 1) == 0
                    && getsockname(listener, $0, &size) == 0 && connect(client, $0, size) == 0
            }
        }
        let server = connected ? accept(listener, nil, nil) : -1
        guard server >= 0 else {
            close(client)
            return nil
        }
        return [client, server]
    }

    /// Stops sharing. Connections that are open end too.
    public func disable() throws {
        for file in [config, sandbox] where FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        disconnect()
    }

    /// Ends open connections, so that Windows comes back with the new settings.
    public func disconnect() {
        // QEMU detaches these processes, so they are found by their settings file.
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pkill")
        p.arguments = ["-U", String(getuid()), "-f", "^\(NSRegularExpression.escapedPattern(for: smbd)) -s \(NSRegularExpression.escapedPattern(for: config.path))"]
        try? p.run()
        p.waitUntilExit()
    }

    func configuration(path: String, macUser: String) -> String {
        let d = state.path
        return """
        [global]
        server role = standalone server
        server min protocol = SMB3
        map to guest = never
        passdb backend = tdbsam:\(d)/passdb.tdb
        username map = \(userMap.path)
        private dir = \(d)
        state directory = \(d)
        cache directory = \(d)
        lock directory = \(d)
        pid directory = \(d)
        ncalrpc dir = \(d)/ncalrpc
        log file = \(d)/log
        max log size = 1000
        load printers = no
        printcap name = /dev/null
        disable spoolss = yes
        # The Mac changes these files too, and Samba can't tell Windows when it
        # does. So Windows must not keep its own copy of an open file.
        oplocks = no
        smb2 leases = no
        # With either of these, Samba first makes a new folder without any
        # permissions, and macOS refuses to rename such a folder.
        store dos attributes = no
        nt acl support = no
        # Otherwise these Windows flags turn into executable bits.
        map archive = no
        map readonly = no
        acl allow execute always = yes

        [\(SharedFolder.shareName)]
        path = \(path)
        read only = no
        valid users = \(macUser)
        wide links = no

        """
    }

    /// Denies everything in the home folder that Windows may not see.
    static func sandboxProfile(for shared: SharedFolder, config: URL) throws -> String {
        func quote(_ path: String) -> String {
            "\"" + path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"") + "\""
        }
        var rules = ["(version 1)", "(allow default)"]
        if shared.isHome {
            // The kernel compares real paths; a rule for any other matches nothing.
            guard let real = realpath(shared.home.path, nil) else { throw VM.VMError.missing(shared.home.path) }
            defer { free(real) }
            let root = String(cString: real)
            // Also for hidden items that don't exist yet.
            let home = NSRegularExpression.escapedPattern(for: root).replacingOccurrences(of: "\\/", with: "/")
            rules.append("(deny file* (regex #\"^\(home)/\\.\"))")
            // Samba makes a new folder under this name, then renames it.
            rules.append("(allow file* (regex #\"^\(home)/\\.::TMPNAME:\"))")
            for name in try shared.privateItems() {
                rules.append("(deny file* (subpath \(quote(root + "/" + name))))")
            }
            // Samba's settings are in Library. They hold no secrets, and
            // Windows still can't list the folders they are in.
            if let real = realpath(config.deletingLastPathComponent().path, nil) {
                defer { free(real) }
                rules.append("(allow file-read* (literal \(quote(String(cString: real) + "/" + config.lastPathComponent))))")
            }
        }
        return rules.joined(separator: "\n") + "\n"
    }

    /// Atomic, because a connection may start at any moment.
    private func update(_ file: URL, with text: String) throws {
        if (try? String(contentsOf: file, encoding: .utf8)) == text { return }
        try text.write(to: file, atomically: true, encoding: .utf8)
    }

    private func setPassword(_ password: String, macUser: String) throws {
        // Only once per password, recognized by its hash.
        let current = state.appendingPathComponent("password.sha256")
        let hash = SHA256.hash(data: Data(password.utf8)).map { String(format: "%02x", $0) }.joined()
        let database = state.appendingPathComponent("passdb.tdb")
        if FileManager.default.fileExists(atPath: database.path),
           (try? String(contentsOf: current, encoding: .utf8)) == hash { return }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: pdbedit)
        p.arguments = ["-s", config.path, "-a", "-t", "-u", macUser]
        let input = Pipe()
        p.standardInput = input
        p.standardOutput = FileHandle.nullDevice
        p.standardError = FileHandle.nullDevice
        try p.run()
        try input.fileHandleForWriting.write(contentsOf: Data("\(password)\n\(password)\n".utf8))
        try input.fileHandleForWriting.close()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else { throw VM.VMError.failed("Samba did not accept the Windows password") }
        guard FileManager.default.createFile(atPath: current.path, contents: Data(hash.utf8), attributes: [.posixPermissions: 0o600]) else {
            throw VM.VMError.failed("cannot write \(current.path)")
        }
    }

    /// Gives the folder a drive letter in Windows, M: if it's free. Runs each
    /// time the session starts and changes nothing once the letter is there.
    static let mapScript = #"""
    $remote = '\#(remotePath)'
    $answer = Join-Path $PSScriptRoot 'mac-drive.txt'
    try {
        $drive = Get-SmbMapping -ErrorAction SilentlyContinue | Where-Object { $_.RemotePath -eq $remote -and $_.LocalPath } | Select-Object -First 1
        if ($drive -and $drive.Status -ne 'OK') {
            net use $drive.LocalPath /delete /y | Out-Null
            $drive = $null
        }
        if (-not $drive) {
            $used = [IO.DriveInfo]::GetDrives().Name + (Get-SmbMapping).LocalPath | ForEach-Object { "$_".Substring(0, [Math]::Min(1, "$_".Length)) }
            $letter = 'M', 'N', 'O', 'P', 'Q', 'R', 'S', 'T', 'U', 'V', 'W', 'X', 'Y', 'Z' | Where-Object { $_ -notin $used } | Select-Object -First 1
            $drive = New-SmbMapping -LocalPath "${letter}:" -RemotePath $remote -Persistent $true -ErrorAction Stop
            $label = 'HKCU:\Software\Microsoft\Windows\CurrentVersion\Explorer\MountPoints2\' + $remote.Replace('\', '#')
            New-Item -Path $label -Force | Out-Null
            Set-ItemProperty -Path $label -Name _LabelFromReg -Value 'Mac'
        }
        $result = $drive.LocalPath
    } catch { $result = "error: $_" }
    [IO.File]::WriteAllText($answer, $result)
    """#
}
