import AppKit
import MacWinBoatCore

let usage = """
usage: macwinboat <command> [options]

commands:
  setup                       Open the setup window: install Windows step by step
  doctor                      Check this Mac for everything macWinBoat needs
  set-vm-dir PATH             Store the VM's disk and state in PATH (e.g. an external volume)
  share-folder PATH|off       Let Windows apps use a Mac folder, as drive M:. For your home
                              folder, hidden items, Library and Applications are left out
  create --drivers PATH [--user NAME] [--edition pro|ltsc-eval] [--key PRODUCT-KEY]
                              Create the VM disk and answer ISO. PATH is a mounted virtio-win ISO
  diagnose                    Print what helps find out why Windows doesn't start
  inspect-disc ISO            Show which Windows setup would install from a disc
  answer-iso --drivers PATH [--edition pro|ltsc-eval] [--key PRODUCT-KEY]
                              Rebuild the answer ISO for an existing VM (e.g. to change edition)
  install --iso PATH [--display]
                              Boot the Windows installer; setup runs unattended and powers off when done
  start [--display]           Start the installed VM in the background
  stop [--force]              Shut Windows down (or kill QEMU with --force)
  status                      Show whether the VM is running
  screenshot PATH             Save the VM's screen as a PNG
  sendkey KEY                 Press one key in the VM (QEMU key name, e.g. ret)
  open 'C:\\path\\app.exe' [--name NAME] [--args ARGS]
                              Open a Windows app as a Mac window. Apps share one connection,
                              so several can be open at once
  menu-bar                    Install and show the menu bar icon (~/Applications/macWinBoat.app)
  sync-apps                   Create a Mac launcher, with icon, for every Start Menu app
  qemu-args [--iso PATH] [--answer PATH] [--tpm SOCKET] [--cpus N] [--memory MiB] [--display]
                              Print the QEMU command for the Windows VM
  rdp-file --user NAME --program 'C:\\path\\app.exe' [--name NAME] [--args ARGS]
                              Print a RemoteApp .rdp file for one Windows app
  freerdp-args --user NAME --program 'C:\\path\\app.exe' [--name NAME]
                              Print FreeRDP arguments that open one Windows app
"""

/// Set when a launcher started us: there is no terminal to print errors to.
nonisolated(unsafe) var showErrorsInAlert = false

func fail(_ message: String) -> Never {
    if showErrorsInAlert {
        CFUserNotificationDisplayAlert(0, kCFUserNotificationStopAlertLevel, nil, nil, nil,
                                       "macWinBoat" as CFString, message as CFString, nil, nil, nil, nil)
    }
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(2)
}

/// Minimal `--flag value` parser; flags without a value map to "".
func parseOptions(_ args: ArraySlice<String>, flags: Set<String> = []) -> [String: String] {
    var options: [String: String] = [:]
    var it = args.makeIterator()
    while let arg = it.next() {
        guard arg.hasPrefix("--") else { fail("unexpected argument: \(arg)\n\n\(usage)") }
        let key = String(arg.dropFirst(2))
        if flags.contains(key) { options[key] = ""; continue }
        guard let value = it.next() else { fail("missing value for \(arg)") }
        options[key] = value
    }
    return options
}

func defaultAppName(_ program: String) -> String {
    program.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last
        .map { String($0).replacingOccurrences(of: ".exe", with: "", options: .caseInsensitive) } ?? program
}

/// Starts the VM if it is off and waits until Windows takes connections.
func ensureWindowsIsRunning(_ vm: VM) throws {
    if !vm.isRunning {
        // Booting takes a while; the menu bar icon shows that it is happening.
        let menu = Launchers.menuBarApp.url
        if FileManager.default.fileExists(atPath: menu.path) {
            try? vm.run("/usr/bin/open", ["-g", menu.path])
        }
        try vm.startInstalled()
    }
    try RDPProbe.waitUntilReady(port: RDPFile.defaultPort)
}

func freeRDPClient() throws -> String {
    guard let client = Doctor().freeRDPClient else { throw VM.VMError.missing("FreeRDP; run `brew install freerdp`") }
    return client
}

/// Reads the Windows Start Menu and refreshes the Mac launchers.
func syncApps() throws -> (written: [String], removed: [String]) {
    let vm = VM()
    let creds = try vm.loadCredentials()
    try ensureWindowsIsRunning(vm)
    let tool = Bundle.main.executablePath ?? CommandLine.arguments[0]
    return try AppScan().run(credentials: creds, client: freeRDPClient()) { apps, icons in
        try Launchers().sync(apps, icons: icons, tool: tool)
    }
}

/// Installs the menu bar app and starts it, replacing a running copy.
@MainActor func installMenuBar(arguments: [String] = []) throws -> URL {
    let app = Launchers.menuBarApp
    // `open` would just keep an old version that is still running.
    let old = NSRunningApplication.runningApplications(withBundleIdentifier: app.identifier)
    old.forEach { $0.terminate() }
    for _ in 0..<50 where old.contains(where: { !$0.isTerminated }) {
        RunLoop.current.run(until: Date().addingTimeInterval(0.1))
    }
    // It carries DockBridge because it also refreshes the helper and launchers.
    try app.write(executable: Bundle.main.executablePath ?? CommandLine.arguments[0], library: DockBridge.library)
    try VM().run("/usr/bin/open", (arguments.isEmpty ? ["-g"] : []) + [app.url.path] + (arguments.isEmpty ? [] : ["--args"] + arguments))
    return app.url
}

// An app that carries its own QEMU, FreeRDP and Samba lets its copies use them.
Tools.registerOwn()

// The menu bar app also takes commands from Terminal, e.g.
// macWinBoat.app/Contents/MacOS/macWinBoat status
let terminalCommand = CommandLine.arguments.dropFirst().first.map { !$0.hasPrefix("-") } ?? false
if Bundle.main.object(forInfoDictionaryKey: Launchers.menuBarKey) != nil, !terminalCommand { MenuBar.run() }

// Inside a launcher app: open the Windows program through the helper, then stay
// in the Dock as that program's icon.
if let program = Bundle.main.object(forInfoDictionaryKey: Launchers.programKey) as? String {
    showErrorsInAlert = true
    let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as? String ?? defaultAppName(program)
    let arguments = Bundle.main.object(forInfoDictionaryKey: Launchers.argumentsKey) as? String
    let appID = Bundle.main.object(forInfoDictionaryKey: Launchers.appIDKey) as? String
    DockApp.run(program: program, appID: appID, attached: CommandLine.arguments.contains("--attach")) {
        let launchers = Launchers()
        guard FileManager.default.fileExists(atPath: launchers.helper.url.path) else {
            throw VM.VMError.missing("the macWinBoat helper; run `macwinboat sync-apps` again")
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        p.arguments = launchers.openArguments(program: program, name: name, arguments: arguments)
        return p
    }
}

let firmwareVarsTemplate = VM.firmwareVarsTemplate
let argv = CommandLine.arguments.dropFirst()
guard let command = argv.first else { print(usage); exit(0) }
let rest = argv.dropFirst()

switch command {
case "doctor":
    let checks = Doctor().run()
    for check in checks {
        print("[\(check.status.rawValue.padding(toLength: 4, withPad: " ", startingAt: 0))] \(check.name): \(check.detail)")
    }
    exit(checks.contains { $0.status == .fail } ? 1 : 0)

case "set-vm-dir":
    guard let path = rest.first, rest.count == 1 else { fail("usage: macwinboat set-vm-dir PATH") }
    let url = URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true).standardizedFileURL
    do {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        var settings = Settings.load()
        settings.vmDirectory = url.path
        try settings.save()
    } catch {
        fail("could not use \(url.path): \(error.localizedDescription)")
    }
    print("VM directory set to \(url.path)")

case "share-folder":
    guard let path = rest.first, rest.count == 1 else { fail("usage: macwinboat share-folder PATH|off") }
    do {
        var settings = Settings.load()
        if path == "off" {
            settings.sharedFolder = nil
        } else {
            let shared = SharedFolder(folder: URL(fileURLWithPath: (path as NSString).expandingTildeInPath, isDirectory: true))
            if let problem = shared.problem { fail("cannot share it: \(problem)") }
            settings.sharedFolder = shared.folder.path
        }
        try settings.save()
        let vm = VM()
        if vm.hasFileSharing {
            if let shared = SharedFolder.chosen {
                let credentials = try vm.loadCredentials()
                try FileSharing().prepare(shared, username: credentials.username, password: credentials.password)
                FileSharing().disconnect()
            } else {
                try FileSharing().disable()
            }
        } else if settings.sharedFolder == nil {
            try FileSharing().disable()
        }
        print(settings.sharedFolder.map { "Windows apps can use \($0), normally as drive M:" } ?? "No Mac folder is shared")
        print("A folder shared for the first time appears the next time macWinBoat connects to Windows")
    } catch { fail("\(error)") }

case "qemu-args":
    let o = parseOptions(rest, flags: ["display"])
    let dir = Paths.vmDirectory
    var config = QEMUConfig(
        qemuBinary: Tools.qemu,
        platform: .host,
        accelerator: o["accel"] ?? "hvf",
        firmwareCode: VM.firmwareCode,
        firmwareVars: dir.appendingPathComponent("efi-vars.fd").path,
        diskImage: dir.appendingPathComponent("windows.qcow2").path,
        installISO: o["iso"],
        answerISO: o["answer"],
        tpmSocket: o["tpm"],
        cpus: o["cpus"].flatMap(Int.init) ?? Platform.vmSize().cpus,
        memoryMiB: o["memory"].flatMap(Int.init) ?? Platform.vmSize().memoryMiB,
        headless: o["display"] == nil,
        fileSharing: FileSharing().forwarding
    )
    config.balloon = Balloon.isUsed()
    print(config.shellCommand)

case "rdp-file", "freerdp-args":
    let o = parseOptions(rest)
    guard let user = o["user"], let program = o["program"] else {
        fail("--user and --program are required\n\n\(usage)")
    }
    let rdp = RDPFile(username: user, program: program, name: o["name"] ?? defaultAppName(program), arguments: o["args"])
    if command == "rdp-file" {
        print(rdp.contents, terminator: "")
    } else {
        print(rdp.freeRDPArguments.joined(separator: " "))
    }

case "create", "answer-iso":
    let o = parseOptions(rest)
    guard let drivers = o["drivers"] else { fail("--drivers is required (a mounted virtio-win ISO)") }
    var edition: Unattend.Edition
    switch o["edition"] ?? "pro" {
    case "pro": edition = .pro
    case "ltsc-eval": edition = .ltscEval
    default: fail("--edition must be pro or ltsc-eval")
    }
    if let key = o["key"] { edition.productKey = key }
    if command == "answer-iso" {
        do {
            let vm = VM()
            try vm.writeAnswerISO(credentials: vm.loadCredentials(), edition: edition,
                                  driversSource: URL(fileURLWithPath: drivers))
            print("Wrote \(vm.answerISO.path) for \(edition.name)")
        } catch { fail("\(error)") }
        exit(0)
    }
    do {
        try VM().create(username: o["user"] ?? "boat", edition: edition,
                        driversSource: URL(fileURLWithPath: drivers),
                        firmwareVarsTemplate: firmwareVarsTemplate)
        print("Created VM in \(Paths.vmDirectory.path)")
    } catch { fail("\(error)") }

case "install", "start":
    let o = parseOptions(rest, flags: ["display"])
    let iso = o["iso"]
    if command == "install", iso == nil { fail("--iso is required") }
    let vm = VM()
    do {
        let headless = o["display"] == nil
        if let iso, command == "install" {
            try vm.startInstaller(iso: iso, headless: headless)
            print("Installer started. Setup is unattended and powers the VM off when it finishes.")
        } else {
            try vm.start(installISO: iso, firmwareCode: VM.firmwareCode, headless: headless)
            print("VM started (pid file \(vm.qemuPidFile.path))")
        }
    } catch { fail("\(error)") }

case "stop":
    let o = parseOptions(rest, flags: ["force"])
    do { try VM().stop(force: o["force"] != nil); print("Stop requested") } catch { fail("\(error)") }

case "status":
    print(VM().isRunning ? "running" : "stopped")

case "screenshot":
    guard let path = rest.first else { fail("usage: macwinboat screenshot PATH") }
    let abs = URL(fileURLWithPath: path).standardizedFileURL.path
    do { try VM().qmp().screenshot(to: abs); print(abs) } catch { fail("\(error)") }

case "sendkey":
    guard let key = rest.first else { fail("usage: macwinboat sendkey KEY") }
    do { try VM().qmp().sendKey(key) } catch { fail("\(error)") }

case "open":
    guard let program = rest.first else { fail("usage: macwinboat open 'C:\\path\\app.exe' [--name NAME]") }
    let o = parseOptions(rest.dropFirst(), flags: ["gui"])
    showErrorsInAlert = o["gui"] != nil
    do {
        let vm = VM()
        let creds = try vm.loadCredentials()
        let rdp = RDPFile(username: creds.username, program: program,
                          name: o["name"] ?? defaultAppName(program), arguments: o["args"])
        try ensureWindowsIsRunning(vm)
        let outcome = try AppSession().open(rdp, password: creds.password, client: freeRDPClient())
        print(outcome == .joinedSession ? "Opened \(rdp.name) in the running session" : "Connected to Windows and opened \(rdp.name)")
    } catch { fail("\(error)") }

case "dock-app":
    // Called by DockBridge for a program that has no launcher.
    guard let program = rest.first else { fail("usage: macwinboat dock-app PROGRAM [--icon PNG]") }
    let o = parseOptions(rest.dropFirst())
    do {
        let app = try DockBridge.makeApp(program: program, icon: o["icon"].map { URL(fileURLWithPath: $0) },
                                         tool: Bundle.main.executablePath ?? CommandLine.arguments[0])
        try VM().run("/usr/bin/open", ["-g", app.path, "--args", "--attach"])
    } catch { fail("\(error)") }

case "menu-bar", "setup":
    do { print("Started \(try installMenuBar(arguments: command == "setup" ? ["--setup"] : []).path)") } catch { fail("\(error)") }

case "sign-in":
    // Types the saved password at Windows' login screen (in the VM window).
    let vm = VM()
    do {
        let qmp = try vm.qmp()
        try qmp.sendKey("ret")          // wake the lock screen
        Thread.sleep(forTimeInterval: 2)
        try qmp.type(try vm.loadCredentials().password)
        try qmp.sendKey("ret")
        print("Typed the password for \(try vm.loadCredentials().username) and pressed Return.")
    } catch { fail("\(error)") }

case "diagnose":
    // Everything that helps find out why Windows doesn't start, for a bug report.
    let vm = VM()
    func sh(_ c: String) -> String {
        let p = Process(); let o = Pipe()
        p.executableURL = URL(fileURLWithPath: "/bin/sh"); p.arguments = ["-c", c]; p.standardOutput = o; p.standardError = o
        try? p.run(); p.waitUntilExit()
        return String(decoding: o.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
    }
    print("Mac: \(sh("sw_vers -productVersion")) \(sh("sysctl -n hw.model")) \(sh("sysctl -n machdep.cpu.brand_string"))")
    print("Kind: \(Platform.host.rawValue), hypervisor: \(Platform.host.hasHypervisor)")
    print("QEMU: \(Tools.qemu)")
    print("VM folder: \(vm.directory.path)")
    print("Files: \(sh("ls -la " + shellQuote(vm.directory.path)))")
    let pid = (try? String(contentsOf: vm.qemuPidFile, encoding: .utf8))?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "none"
    print("QEMU pid \(pid): \(sh("ps -o pid=,%cpu=,etime=,state= -p \(pid)"))")
    print("QEMU command: \(sh("ps -o command= -p \(pid)"))")
    print("Installing: \(vm.isInstalling), running: \(vm.isRunning)")
    do {
        let qmp = try vm.qmp()
        print("Status: \(String(describing: try qmp.execute("query-status")))")
        print("Accelerator: \((try? qmp.execute("query-accelerators")).map { String(describing: $0) } ?? "not reported by this QEMU (it was started with -accel hvf only)")")
        for info in ["info registers", "info pic", "info mtree -f"] {
            let out = (try? qmp.execute("human-monitor-command", arguments: ["command-line": info])) as? String ?? "?"
            print("\(info):\n\(out.split(separator: "\n").prefix(info == "info registers" ? 12 : 30).joined(separator: "\n"))")
        }
        let shot = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Desktop/macwinboat-screen.png")
        try qmp.screenshot(to: shot.path)
        print("Screen saved to \(shot.path)")
    } catch { print("QEMU control: \(error)") }
    // When QEMU has stopped: what it said, and macOS's report if it crashed.
    print("qemu.log (end):\n\(sh("tail -n 40 " + shellQuote(vm.logFile.path)))")
    let reports = sh("ls -t ~/Library/Logs/DiagnosticReports/qemu-system-* /Library/Logs/DiagnosticReports/qemu-system-* 2>/dev/null | head -1")
    if reports.isEmpty {
        print("No QEMU crash report from macOS")
    } else {
        print("Newest QEMU crash report: \(reports)")
        print(sh("head -c 3000 " + shellQuote(reports)))
    }

case "inspect-disc":
    guard let path = rest.first else { fail("usage: macwinboat inspect-disc WINDOWS.iso") }
    do {
        let disc = try WindowsISO.inspect(URL(fileURLWithPath: path))
        print("Installs: \(disc.title) (image \(disc.edition.index.map(String.init) ?? "by name"))")
        print(disc.needsKey ? "Needs your product key" : disc.edition.productKey == nil ? "No key needed" : "Uses a generic key; enter yours to activate Windows")
    } catch { fail("\(error)") }

case "bundle-app":
    // Used by scripts/build-app.sh, which then adds the tools.
    guard let folder = rest.first, rest.count == 1 else { fail("usage: macwinboat bundle-app FOLDER") }
    do {
        let menu = Launchers.menuBarApp
        let app = AppBundle(name: "macWinBoat", directory: URL(fileURLWithPath: folder, isDirectory: true), hidden: true,
                            extraInfo: [Launchers.menuBarKey: "1"], identifier: menu.identifier)
        try app.write(executable: Bundle.main.executablePath ?? CommandLine.arguments[0], library: DockBridge.library)
        print(app.url.path)
    } catch { fail("\(error)") }

case "sync-apps":
    do {
        let result = try syncApps()
        print("\(result.written.count) launchers in \(Launchers().directory.path):")
        result.written.sorted().forEach { print("  \($0)") }
        if !result.removed.isEmpty { print("Removed: \(result.removed.sorted().joined(separator: ", "))") }
    } catch { fail("\(error)") }

case "-h", "--help", "help":
    print(usage)

default:
    fail("unknown command: \(command)\n\n\(usage)")
}
