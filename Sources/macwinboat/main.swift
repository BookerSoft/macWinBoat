import Foundation
import MacWinBoatCore

let usage = """
usage: macwinboat <command> [options]

commands:
  doctor                      Check this Mac for everything macWinBoat needs
  set-vm-dir PATH             Store the VM's disk and state in PATH (e.g. an external volume)
  create --drivers PATH [--user NAME] [--edition pro|ltsc-eval]
                              Create the VM disk and answer ISO. PATH is a mounted virtio-win ISO
  answer-iso --drivers PATH [--edition pro|ltsc-eval]
                              Rebuild the answer ISO for an existing VM (e.g. to change edition)
  install --iso PATH [--display]
                              Boot the Windows installer; setup runs unattended and powers off when done
  start [--display]           Start the installed VM in the background
  stop [--force]              Shut Windows down (or kill QEMU with --force)
  status                      Show whether the VM is running
  screenshot PATH             Save the VM's screen as a PNG
  sendkey KEY                 Press one key in the VM (QEMU key name, e.g. ret)
  open 'C:\\path\\app.exe' [--name NAME]
                              Open one Windows app as a Mac window (FreeRDP RemoteApp)
  qemu-args [--iso PATH] [--answer PATH] [--tpm SOCKET] [--cpus N] [--memory MiB] [--display]
                              Print the QEMU command for the Windows VM
  rdp-file --user NAME --program 'C:\\path\\app.exe' [--name NAME] [--args ARGS]
                              Print a RemoteApp .rdp file for one Windows app
  freerdp-args --user NAME --program 'C:\\path\\app.exe' [--name NAME]
                              Print FreeRDP arguments that open one Windows app
"""

func fail(_ message: String) -> Never {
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

let firmwareCode = Paths.firmwareCode(forQEMUAt: "/opt/homebrew/bin/qemu-system-aarch64")
    ?? "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"
let firmwareVarsTemplate = URL(fileURLWithPath: firmwareCode)
    .deletingLastPathComponent().appendingPathComponent("edk2-arm-vars.fd").path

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

case "qemu-args":
    let o = parseOptions(rest, flags: ["display"])
    let dir = Paths.vmDirectory
    let config = QEMUConfig(
        firmwareCode: firmwareCode,
        firmwareVars: dir.appendingPathComponent("efi-vars.fd").path,
        diskImage: dir.appendingPathComponent("windows.qcow2").path,
        installISO: o["iso"],
        answerISO: o["answer"],
        tpmSocket: o["tpm"],
        cpus: o["cpus"].flatMap(Int.init) ?? 4,
        memoryMiB: o["memory"].flatMap(Int.init) ?? 8192,
        headless: o["display"] == nil
    )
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
    guard let edition = Unattend.Edition(rawValue: o["edition"] ?? "pro") else {
        fail("--edition must be one of: \(Unattend.Edition.allCases.map(\.rawValue).joined(separator: ", "))")
    }
    if command == "answer-iso" {
        do {
            let vm = VM()
            try vm.writeAnswerISO(credentials: vm.loadCredentials(), edition: edition,
                                  driversSource: URL(fileURLWithPath: drivers))
            print("Wrote \(vm.answerISO.path) for edition \(edition.rawValue)")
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
        try vm.start(installISO: iso, firmwareCode: firmwareCode, headless: o["display"] == nil)
        print("VM started (pid file \(vm.qemuPidFile.path))")
        if command == "install" {
            // The Windows ISO waits a few seconds for "Press any key to boot from
            // CD or DVD". Keep this window short: later, Setup's focused button
            // is Cancel, and an Enter there would abort the install.
            let qmp = try vm.qmp()
            for _ in 0..<10 {
                try? qmp.sendKey("ret")
                Thread.sleep(forTimeInterval: 1)
            }
            print("Installer started. Setup is unattended and powers the VM off when it finishes.")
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
    let o = parseOptions(rest.dropFirst())
    do {
        let creds = try VM().loadCredentials()
        let rdp = RDPFile(username: creds.username, program: program,
                          name: o["name"] ?? defaultAppName(program))
        guard let client = Doctor().freeRDPClient else { fail("FreeRDP not found; run `brew install freerdp`") }
        let bundle = AppBundle(name: rdp.name)
        try bundle.write(client: client)
        let p = Process()
        p.executableURL = bundle.executable
        p.arguments = rdp.freeRDPArguments + ["/from-stdin:force"]
        let stdin = Pipe()
        p.standardInput = stdin
        try p.run()
        stdin.fileHandleForWriting.write(Data((creds.password + "\n").utf8))
        try stdin.fileHandleForWriting.close()
        p.waitUntilExit()
        exit(p.terminationStatus)
    } catch { fail("\(error)") }

case "-h", "--help", "help":
    print(usage)

default:
    fail("unknown command: \(command)\n\n\(usage)")
}
