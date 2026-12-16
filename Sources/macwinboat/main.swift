import Foundation
import MacWinBoatCore

let usage = """
usage: macwinboat <command> [options]

commands:
  doctor                      Check this Mac for everything macWinBoat needs
  set-vm-dir PATH             Store the VM's disk and state in PATH (e.g. an external volume)
  qemu-args [--iso PATH] [--virtio PATH] [--tpm SOCKET] [--cpus N] [--memory MiB] [--display]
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
    let firmware = Paths.firmwareCode(forQEMUAt: "/opt/homebrew/bin/qemu-system-aarch64")
        ?? "/opt/homebrew/share/qemu/edk2-aarch64-code.fd"
    let config = QEMUConfig(
        firmwareCode: firmware,
        firmwareVars: dir.appendingPathComponent("efi-vars.fd").path,
        diskImage: dir.appendingPathComponent("windows.qcow2").path,
        installISO: o["iso"],
        virtioDriversISO: o["virtio"],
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
    let defaultName = program.split(whereSeparator: { $0 == "\\" || $0 == "/" }).last
        .map { String($0).replacingOccurrences(of: ".exe", with: "", options: .caseInsensitive) } ?? program
    let rdp = RDPFile(username: user, program: program, name: o["name"] ?? defaultName, arguments: o["args"])
    if command == "rdp-file" {
        print(rdp.contents, terminator: "")
    } else {
        print(rdp.freeRDPArguments.joined(separator: " "))
    }

case "-h", "--help", "help":
    print(usage)

default:
    fail("unknown command: \(command)\n\n\(usage)")
}
