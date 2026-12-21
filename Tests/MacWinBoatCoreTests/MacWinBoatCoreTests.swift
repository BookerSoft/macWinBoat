import Security
import Foundation
import Testing
@testable import MacWinBoatCore

@Suite struct QEMUConfigTests {
    let base = QEMUConfig(firmwareCode: "/fw/code.fd", firmwareVars: "/vm/vars.fd", diskImage: "/vm/win.qcow2")

    @Test func usesHVFAndHostCPU() {
        let args = base.arguments
        #expect(args.contains("hvf"))
        #expect(args.contains("host"))
    }

    @Test func forwardsRDPOnLoopbackOnly() {
        let netdev = base.arguments.first { $0.hasPrefix("user,id=net0") }
        #expect(netdev?.contains("hostfwd=tcp:127.0.0.1:13389-:3389") == true)
        #expect(netdev?.contains("hostfwd=tcp::") == false)
    }

    @Test func attachesISOsAndTPMWhenGiven() {
        var config = base
        config.installISO = "/iso/win.iso"
        config.answerISO = "/iso/answer.iso"
        config.tpmSocket = "/vm/tpm.sock"
        let joined = config.arguments.joined(separator: " ")
        #expect(joined.contains("file=/iso/win.iso"))
        #expect(joined.contains("file=/iso/answer.iso"))
        #expect(joined.contains("tpm-tis-device"))
    }

    @Test func headlessTurnsDisplayOff() {
        #expect(base.arguments.contains("none"))
        var withDisplay = base
        withDisplay.headless = false
        withDisplay.pidFile = "/vm/qemu.pid"
        // A window, and no -daemonize, which would crash QEMU's window.
        #expect(withDisplay.arguments.joined(separator: " ").contains("-display cocoa"))
        #expect(!withDisplay.arguments.contains("-daemonize") && withDisplay.arguments.contains("-pidfile"))
    }

    @Test func quotesPathsWithSpaces() {
        #expect(shellQuote("/Library/Application Support/x") == "'/Library/Application Support/x'")
        #expect(shellQuote("/plain/path") == "/plain/path")
    }
}

@Suite struct RDPFileTests {
    let rdp = RDPFile(username: "boat", program: #"C:\Windows\System32\notepad.exe"#, name: "Notepad")

    @Test func isRemoteAppMode() {
        #expect(rdp.contents.contains("remoteapplicationmode:i:1\r\n"))
        #expect(rdp.contents.contains(#"remoteapplicationprogram:s:C:\Windows\System32\notepad.exe"#))
        #expect(rdp.contents.contains("full address:s:127.0.0.1:13389"))
    }

    @Test func freeRDPOpensTheApp() {
        #expect(rdp.freeRDPArguments.contains(#"/app:program:C:\Windows\System32\notepad.exe,name:Notepad"#))
        #expect(!rdp.freeRDPArguments.contains { $0.hasPrefix("/p:") })
    }
}

@Suite struct SettingsTests {
    @Test func roundTripsVMDirectory() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString).appendingPathComponent("config.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(Settings.load(from: url) == Settings())
        try Settings(vmDirectory: "/Volumes/Data1/macWinBoat").save(to: url)
        #expect(Settings.load(from: url).vmDirectory == "/Volumes/Data1/macWinBoat")
    }
}

@Suite struct UnattendTests {
    let unattend = Unattend(username: "boat", password: "Pa55&<word>")

    @Test func isWellFormedXML() throws {
        let doc = try XMLDocument(xmlString: unattend.xml)
        #expect(doc.rootElement()?.name == "unattend")
    }

    @Test func targetsArmAndEscapesPassword() {
        #expect(unattend.xml.contains(#"processorArchitecture="arm64""#))
        #expect(!unattend.xml.contains("amd64"))
        #expect(unattend.xml.contains("Pa55&amp;&lt;word&gt;"))
    }

    @Test func enablesRDPAndRemoteApp() {
        #expect(unattend.xml.contains("fDenyTSConnections /t REG_DWORD /d 0"))
        #expect(unattend.xml.contains("fDisabledAllowList /t REG_DWORD /d 1"))
        #expect(unattend.xml.contains(#"if exist %d:\macwinboat.tag pnputil /add-driver %d:\drivers\*.inf"#))
    }

    @Test func ltscEvalUsesIndexAndNoKey() throws {
        let ltsc = Unattend(username: "boat", password: "x", edition: .ltscEval)
        #expect(ltsc.xml.contains("<Key>/IMAGE/INDEX</Key><Value>1</Value>"))
        #expect(!ltsc.xml.contains("<ProductKey>"))
        _ = try XMLDocument(xmlString: ltsc.xml)
        #expect(unattend.xml.contains("<Value>Windows 11 Pro</Value>"))
        #expect(unattend.xml.contains("<ProductKey>"))
    }

    @Test func passwordsAreStrong() {
        let p = randomPassword()
        #expect(p.count == 24)
        #expect(p.contains(where: \.isUppercase) && p.contains(where: \.isLowercase) && p.contains(where: \.isNumber))
    }
}

@Suite struct AppBundleTests {
    @Test func writesSignedBundleNamedAfterTheApp() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let bundle = AppBundle(name: "Notepad", directory: dir)
        try bundle.write(executable: "/usr/bin/true")
        try bundle.write(executable: "/usr/bin/true") // rewriting works too
        #expect(Bundle(url: bundle.url)?.infoDictionary?["CFBundleName"] as? String == "Notepad")
        #expect(FileManager.default.isExecutableFile(atPath: bundle.executable.path))
        try VM().run("/usr/bin/codesign", ["--verify", "--strict", bundle.url.path])
    }

    @Test func namesStayInsideTheDirectory() {
        let dir = URL(fileURLWithPath: "/apps")
        #expect(AppBundle(name: "../evil", directory: dir).url.path == "/apps/-evil.app")
        #expect(AppBundle(name: "..", directory: dir).url.path == "/apps/Windows App.app")
        #expect(AppBundle(name: "a b").identifier != AppBundle(name: "ab").identifier)
    }
}

@Suite struct AppSessionTests {
    let rdp = RDPFile(username: "boat", program: #"C:\Windows\System32\notepad.exe"#, name: "Notepad", arguments: #"C:\a b.txt"#)

    @Test func sendsTheAppToAListeningFIFO() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let session = AppSession(runtimeDirectory: dir, logFile: dir.appendingPathComponent("log"))
        let fifo = dir.appendingPathComponent("freerdp-rail-v1-test.fifo").path
        #expect(mkfifo(fifo, 0o600) == 0)
        #expect(session.connectFIFO() == nil) // a stale FIFO has no reader

        let reader = Foundation.open(fifo, O_RDONLY | O_NONBLOCK)
        defer { close(reader) }
        #expect(try session.open(rdp, password: "x", client: "/usr/bin/false") == .joinedSession)
        var buffer = [UInt8](repeating: 0, count: 4096)
        let count = read(reader, &buffer, buffer.count)
        let json = try JSONSerialization.jsonObject(with: Data(buffer[0..<max(count, 0)])) as? [String: Any]
        #expect(json?["program"] as? String == rdp.program)
        #expect(json?["arguments"] as? String == rdp.arguments)
        #expect(json?["flags"] as? Int == 0)
    }

    @Test func onlyNewLogLinesCountAsRefusals() throws {
        let log = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: log) }
        try "RAIL exec error: old\n".write(to: log, atomically: true, encoding: .utf8)
        let session = AppSession(logFile: log)
        #expect(session.launchWasRefused(after: 0))
        #expect(!session.launchWasRefused(after: session.logSize))
    }

    @Test func sharedSessionsTakeAppsFromTheFIFOOnly() {
        #expect(rdp.sharedSessionArguments.contains("/app:command-pipe"))
        #expect(!rdp.freeRDPArguments.contains { $0.contains("command-pipe") })
    }
}

@Suite struct LauncherTests {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    var launchers: Launchers {
        Launchers(directory: dir.appendingPathComponent("apps"), helperDirectory: dir)
    }
    let paint = WindowsApp(name: "Paint", program: #"C:\paint.exe"#, arguments: "", icon: "../../etc/passwd")
    let tool = WindowsApp(name: "Tool", program: #"C:\tool.exe"#, arguments: "/7", icon: nil)

    @Test func syncAddsUpdatesAndRemovesOnlyItsOwnLaunchers() throws {
        defer { try? FileManager.default.removeItem(at: dir) }
        let mine = launchers.directory.appendingPathComponent("Mine.app/Contents")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        #expect(try launchers.sync([paint, tool, paint], icons: dir, tool: "/usr/bin/true").written == ["Paint", "Tool"])
        let info = Bundle(url: launchers.directory.appendingPathComponent("Tool.app"))?.infoDictionary
        #expect(info?[Launchers.programKey] as? String == tool.program)
        #expect(info?[Launchers.argumentsKey] as? String == "/7")
        #expect(try launchers.sync([paint], icons: dir, tool: "/usr/bin/true").removed == ["Tool"])
        #expect(FileManager.default.fileExists(atPath: mine.path))
    }

    @Test func parsesTheScanReply() throws {
        let ok = #"{"apps":[{"name":"Paint","program":"C:\\p.exe","arguments":"","icon":null}]}"#
        #expect(try AppScan.parse(Data(ok.utf8)).first?.program == #"C:\p.exe"#)
        #expect(throws: VM.VMError.self) { try AppScan.parse(Data(#"{"error":"nope"}"#.utf8)) }
    }

    @Test func probeFailsWhenNothingListens() {
        #expect(!RDPProbe.isReady(port: 1, timeout: 1))
    }
}

@Suite struct WindowsStateTests {
    @Test func followsABootAndAShutdown() {
        var t = WindowsStateTracker()
        t.update(vmExists: true, vmRunning: false) { false }; #expect(t.state == .off)
        t.update(vmExists: true, vmRunning: true) { false }; #expect(t.state == .starting)
        t.update(vmExists: true, vmRunning: true) { true }; #expect(t.state == .running)
        t.requestedStop(); #expect(t.state == .shuttingDown)
        t.update(vmExists: true, vmRunning: true) { true }; #expect(t.state == .shuttingDown)
        t.update(vmExists: true, vmRunning: false) { false }; #expect(t.state == .off)
        t.update(vmExists: true, vmRunning: true) { false }; #expect(t.state == .starting)
    }

    @Test func noticesAShutdownStartedElsewhereAndAMissingDrive() {
        var t = WindowsStateTracker()
        t.update(vmExists: true, vmRunning: true) { true }
        t.update(vmExists: true, vmRunning: true) { false }; #expect(t.state == .shuttingDown)
        t.update(vmExists: false, vmRunning: false) { false }; #expect(t.state == .unavailable)
    }

    @Test func anIgnoredShutdownGoesBackToRunning() {
        var t = WindowsStateTracker()
        t.update(vmExists: true, vmRunning: true) { true }
        t.requestedStop(); t.stopTimedOut()
        t.update(vmExists: true, vmRunning: true) { true }; #expect(t.state == .running)
    }

    @Test func aPidFileOnlyCountsForItsOwnProgram() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: file) }
        try "\(getpid())\n".write(to: file, atomically: true, encoding: .utf8)
        let me = try #require(Bundle.main.executablePath)
        #expect(VM().livePid(from: file, of: "/opt/homebrew/bin/qemu-system-aarch64") == nil)
        #expect(VM().livePid(from: file, of: CommandLine.arguments.first ?? me) == getpid())
    }
}

@Suite struct SharedFolderTests {
    /// A fake home with the kinds of items a real one has.
    func withHome(_ body: (URL, SharedFolder) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        let home = root.appendingPathComponent("home"), links = root.appendingPathComponent("links")
        defer {
            try? fm.setAttributes([.posixPermissions: 0o700], ofItemAtPath: links.path)
            try? fm.removeItem(at: root)
        }
        for name in ["Documents", ".ssh", "Library", "Applications", "vms/windows"] {
            try fm.createDirectory(at: home.appendingPathComponent(name), withIntermediateDirectories: true)
        }
        try "hi".write(to: home.appendingPathComponent("note.txt"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(atPath: home.appendingPathComponent("keys").path,
                                  withDestinationPath: home.appendingPathComponent(".ssh").path)
        try body(home, SharedFolder(folder: home, home: home, links: links,
                                    vmDirectory: home.appendingPathComponent("vms/windows")))
    }

    @Test func homeLeavesOutPrivateItems() throws {
        try withHome { _, shared in
            let path = try shared.prepare()
            #expect(try FileManager.default.contentsOfDirectory(atPath: path).sorted() == ["Documents", "note.txt"])
            #expect(throws: (any Error).self) { try "x".write(toFile: path + "/new.txt", atomically: false, encoding: .utf8) }
            try "x".write(toFile: path + "/Documents/new.txt", atomically: false, encoding: .utf8)
        }
    }

    @Test func linksFollowTheHomeFolderWithoutDeletingAnything() throws {
        try withHome { home, shared in
            let fm = FileManager.default, path = try shared.prepare()
            try fm.moveItem(at: home.appendingPathComponent("Documents"), to: home.appendingPathComponent("Papers"))
            _ = try shared.prepare()
            #expect(try fm.contentsOfDirectory(atPath: path).sorted() == ["Papers", "note.txt"])
            #expect(fm.fileExists(atPath: home.appendingPathComponent("note.txt").path))
        }
    }

    /// Runs real commands inside the real sandbox.
    @Test func sandboxBlocksPrivateItems() throws {
        try withHome { home, shared in
            let fm = FileManager.default
            for file in [".ssh/id", "Library/mail", "vms/windows/credentials.json", "Documents/ok"] {
                try "text".write(to: home.appendingPathComponent(file), atomically: true, encoding: .utf8)
            }
            try fm.createDirectory(at: home.appendingPathComponent("Documents/app/Library"), withIntermediateDirectories: true)
            try fm.createSymbolicLink(atPath: home.appendingPathComponent("Documents/link").path,
                                      withDestinationPath: home.appendingPathComponent(".ssh").path)
            let profile = try FileSharing.sandboxProfile(for: shared, config: home.appendingPathComponent("Library/smb/smb.conf"))
            func works(_ command: String, _ path: String) throws -> Bool {
                let p = Process()
                p.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
                p.arguments = ["-p", profile, command, home.appendingPathComponent(path).path]
                p.standardOutput = FileHandle.nullDevice
                p.standardError = FileHandle.nullDevice
                try p.run()
                p.waitUntilExit()
                return p.terminationStatus == 0
            }
            for path in ["note.txt", "Documents/ok"] { #expect(try works("/bin/cat", path), "\(path)") }
            #expect(try works("/usr/bin/touch", "new.txt"))
            #expect(try works("/bin/mkdir", ".::TMPNAME:D:1:new")) // how Samba makes folders
            #expect(try works("/usr/bin/touch", "Documents/app/Library/.file"))
            for path in [".ssh/id", "Library/mail", "LIBRARY/mail", "vms/windows/credentials.json", "Documents/link/id"] {
                #expect(try !works("/bin/cat", path), "\(path)")
            }
            for path in [".zshrc", "Library/new", "Applications/new"] { #expect(try !works("/usr/bin/touch", path), "\(path)") }
        }
    }

    /// With its settings in the hidden Library folder, as on a real Mac.
    @Test(.enabled(if: FileSharing().isInstalled)) func sambaAnswers() throws {
        try withHome { home, shared in
            var sharing = FileSharing(directory: home.appendingPathComponent("Library/smb"),
                                      state: FileManager.default.temporaryDirectory.appendingPathComponent("mwb-\(getpid())"))
            // MWB_TEST_DEPS=…/deps-x86_64 tests the copy inside a built app.
            if let deps = ProcessInfo.processInfo.environment["MWB_TEST_DEPS"] {
                sharing.smbd = deps + "/bin/samba-dot-org-smbd"
                sharing.pdbedit = deps + "/bin/pdbedit"
            }
            defer { try? FileManager.default.removeItem(at: sharing.state) }
            #expect(!sharing.answers())
            try sharing.prepare(shared, username: "boat", password: "test only")
            #expect(sharing.answers())
        }
    }

    @Test func fileSharingCommandSurvivesSpacesAndCommas() {
        let sharing = FileSharing(directory: URL(fileURLWithPath: "/tmp/a b,c"))
        #expect(sharing.command.contains("-f '/tmp/a b,c/sandbox.sb'"))
        if let forwarding = sharing.forwarding {
            #expect(forwarding.hasPrefix("guestfwd=tcp:10.0.2.4:445-cmd:"))
            #expect(forwarding.contains("/tmp/a b,,c/smb.conf"))
        }
    }

    @Test func refusesFoldersThatHoldSecrets() throws {
        try withHome { home, _ in
            func problem(_ url: URL) -> String? {
                SharedFolder(folder: url, home: home, links: home, vmDirectory: home.appendingPathComponent("vms/windows")).problem
            }
            #expect(problem(URL(fileURLWithPath: "/")) != nil)
            #expect(problem(home.deletingLastPathComponent()) != nil)
            #expect(problem(home.appendingPathComponent("vms")) != nil)
            #expect(problem(home.appendingPathComponent("missing")) != nil)
            #expect(problem(home.appendingPathComponent("Documents")) == nil)
        }
    }
}

@Suite struct DockBridgeTests {
    @Test func findsTheLibraryInABuildAndInABundle() throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString).resolvingSymlinksInPath()
        defer { try? fm.removeItem(at: root) }
        for folder in ["build", "A.app/Contents/MacOS", "A.app/Contents/Frameworks", "empty"] {
            try fm.createDirectory(at: root.appendingPathComponent(folder), withIntermediateDirectories: true)
        }
        for folder in ["build", "A.app/Contents/Frameworks"] {
            try Data().write(to: root.appendingPathComponent("\(folder)/libDockBridge.dylib"))
        }
        func found(_ path: String) -> String? { DockBridge.library(forExecutable: root.appendingPathComponent(path).path)?.path }
        #expect(found("build/macwinboat") == root.path + "/build/libDockBridge.dylib")
        #expect(found("A.app/Contents/MacOS/A") == root.path + "/A.app/Contents/Frameworks/libDockBridge.dylib")
        #expect(found("empty/macwinboat") == nil)
    }

    @Test func launchersShowInTheDockAndOtherHelpersDoNot() {
        #expect(AppBundle(name: "Paint").infoPlist["LSUIElement"] == nil)
        #expect(Launchers().helper.infoPlist["LSUIElement"] as? Bool == true)
        #expect(Launchers.menuBarApp.infoPlist["LSUIElement"] as? Bool == true)
    }
}

@Suite struct SetupMediaTests {
    typealias Image = WIM.Image

    /// A file with just the parts of a WIM that are read.
    func wim(_ xml: String, cutOff: Int = 0) throws -> URL {
        let listing = Data([0xFF, 0xFE]) + xml.data(using: .utf16LittleEndian)!
        func bytes(_ n: Int) -> Data { withUnsafeBytes(of: UInt64(n).littleEndian) { Data($0) } }
        var file = Data("MSWIM\0\0\0".utf8) + Data(count: 64)
        file += bytes(listing.count | 2 << 56) + bytes(300) + Data(count: 300 - 88) + listing
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try file.dropLast(cutOff).write(to: url)
        return url
    }

    @Test func readsTheImagesOnADisc() throws {
        let url = try wim("<WIM><IMAGE INDEX=\"1\"><WINDOWS><ARCH>12</ARCH><EDITIONID>Professional</EDITIONID></WINDOWS><NAME>Windows 11 Pro</NAME></IMAGE></WIM>")
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(try WIM.images(in: url) == [Image(name: "Windows 11 Pro", editionID: "Professional", architecture: 12)])
        let server = try wim("""
            <WIM><IMAGE INDEX="1"><WINDOWS><ARCH>9</ARCH><EDITIONID>ServerStandard</EDITIONID><INSTALLATIONTYPE>Server Core</INSTALLATIONTYPE><VERSION><BUILD>26100</BUILD></VERSION></WINDOWS><NAME>Core</NAME></IMAGE>\
            <IMAGE INDEX="2"><WINDOWS><ARCH>9</ARCH><EDITIONID>ServerStandard</EDITIONID><INSTALLATIONTYPE>Server</INSTALLATIONTYPE><VERSION><BUILD>26100</BUILD></VERSION></WINDOWS><NAME>Desktop</NAME></IMAGE></WIM>
            """)
        defer { try? FileManager.default.removeItem(at: server) }
        #expect(try WIM.images(in: server).last == Image(name: "Desktop", editionID: "ServerStandard", architecture: 9,
                                                          index: 2, installationType: "Server", build: 26100))
    }

    @Test func noticesAnUnfinishedDownload() throws {
        let url = try wim("<WIM><IMAGE INDEX=\"1\"></IMAGE></WIM>", cutOff: 10)
        defer { try? FileManager.default.removeItem(at: url) }
        #expect(throws: VM.VMError.self) { try WIM.images(in: url) }
    }

    @Test func picksAnInstallableEdition() throws {
        let home = Image(name: "Windows 11 Home", editionID: "Core", architecture: 12, index: 1)
        let pro = Image(name: "Windows 11 Pro", editionID: "Professional", architecture: 12, index: 6)
        let ltsc = Image(name: "LTSC Evaluation", editionID: "IoTEnterpriseSEval", architecture: 12, build: 26100)
        let intel = Image(name: "Windows 11 Pro", editionID: "Professional", architecture: 9)
        // Consumer disc: Pro, by its number, with the retail generic key.
        let consumer = try WindowsISO.choose(from: [home, pro], platform: .appleSilicon)
        #expect(consumer.edition == Unattend.Edition(name: "Windows 11 Pro", index: 6, productKey: "VK7JG-NPHTM-C97JM-9MPGT-3V66T"))
        #expect(!consumer.needsKey)
        // Evaluation: no key.
        #expect(try WindowsISO.choose(from: [ltsc], platform: .appleSilicon).edition.productKey == nil)
        #expect(throws: VM.VMError.self) { try WindowsISO.choose(from: [home], platform: .appleSilicon) }
        #expect(throws: VM.VMError.self) { try WindowsISO.choose(from: [intel], platform: .appleSilicon) }
        // An Intel Mac wants exactly the other one.
        #expect(try WindowsISO.choose(from: [intel], platform: .intel).edition.name == "Windows 11 Pro")
        #expect(throws: VM.VMError.self) { try WindowsISO.choose(from: [pro], platform: .intel) }
        // Business disc: Enterprise beats Education; volume key.
        let edu = Image(name: "Windows 10 Education", editionID: "Education", architecture: 9, index: 1, build: 19045)
        let ent = Image(name: "Windows 10 Enterprise", editionID: "Enterprise", architecture: 9, index: 3, build: 19045)
        let business = try WindowsISO.choose(from: [edu, ent], platform: .intel)
        #expect(business.edition.index == 3 && business.edition.productKey == "NPPR9-FWDCX-D2C8J-H872K-2YT43")
        // Full LTSC disc (not the trial) gets its volume key.
        let iot = Image(name: "Windows 11 IoT Enterprise LTSC", editionID: "IoTEnterpriseS", architecture: 12, build: 26100)
        #expect(try WindowsISO.choose(from: [iot], platform: .appleSilicon).edition.productKey == "KBN8V-HFGQ4-MGXVD-347P6-PDQGT")
        // Server: the desktop version, not Server Core.
        let core = Image(name: "Server Standard Core", editionID: "ServerStandard", architecture: 9, index: 1, installationType: "Server Core", build: 26100)
        let desktop = Image(name: "Server Standard (Desktop Experience)", editionID: "ServerStandard", architecture: 9, index: 2, installationType: "Server", build: 26100)
        #expect(try WindowsISO.choose(from: [core, desktop], platform: .intel).edition.index == 2)
        // An edition with no known key needs the user's, which then wins.
        let odd = Image(name: "Windows 11 SE", editionID: "CloudEdition", architecture: 12)
        let disc = WindowsISO(url: URL(fileURLWithPath: "/x.iso"), title: "SE",
                              edition: try WindowsISO.choose(from: [odd], platform: .appleSilicon).edition, needsKey: true)
        #expect(disc.needsKey && !disc.with(key: " abcde-12345 ").needsKey)
        #expect(disc.with(key: "abcde-12345").edition.productKey == "ABCDE-12345")
    }

    @Test func sizesWindowsToTheMac() {
        let gb: UInt64 = 1 << 30
        #expect(Platform.vmSize(memoryBytes: 8 * gb, processors: 4) == (cpus: 3, memoryMiB: 4096))   // Mac mini 2018, base
        #expect(Platform.vmSize(memoryBytes: 16 * gb, processors: 6) == (cpus: 4, memoryMiB: 8192))
        #expect(Platform.vmSize(memoryBytes: 64 * gb, processors: 12) == (cpus: 4, memoryMiB: 8192))
        #expect(Platform.vmSize(memoryBytes: 12 * gb, processors: 2) == (cpus: 2, memoryMiB: 6144))
    }

    @Test func intelMacsRunAnIntelPC() {
        var config = QEMUConfig(platform: .intel, firmwareCode: "/fw/x.fd", firmwareVars: "/vm/v.fd",
                                diskImage: "/vm/w.qcow2", installISO: "/w.iso", answerISO: "/a.iso", tpmSocket: "/vm/tpm.sock")
        #expect(config.arguments.contains("ide-cd,drive=cd0,bus=ide.0,bootindex=1"))
        #expect(config.arguments.contains("ide-cd,drive=cd1,bus=ide.1,bootindex=2"))
        let args = config.arguments.joined(separator: " ")
        #expect(args.contains("-machine q35 -accel hvf -cpu Skylake-Client-v4,-rdtscp,-vmx"))
        #expect(args.contains("-device e1000e,netdev=net0,romfile=") && args.contains("-device VGA"))
        #expect(args.contains("tpm-tis,tpmdev=tpm0") && !args.contains("ramfb") && !args.contains("virtio-net"))
        config.balloon = true
        #expect(config.arguments.contains("virtio-balloon-pci,id=balloon0"))
        #expect(Balloon.target(for: .critical) == 4096 && Balloon.target(for: .normal) == 6656)
        #expect(Balloon.isUsed(on: .intel) && !Balloon.isUsed(on: .appleSilicon))
        config.platform = .appleSilicon
        #expect(config.arguments.joined(separator: " ").contains("-machine virt,highmem=on"))
        let xml = Unattend(username: "boat", password: "x", platform: .intel).xml
        #expect(xml.contains(#"processorArchitecture="amd64""#) && !xml.contains("arm64"))
        #expect(Unattend(username: "boat", password: "x", platform: .appleSilicon).xml.contains(#"processorArchitecture="arm64""#))
    }

    @Test func picksAFolderForTheVM() {
        let drive = URL(fileURLWithPath: "/tmp/drive", isDirectory: true)
        #expect(SetupLocation.vmFolder(in: drive).path == "/tmp/drive/macWinBoat")
        #expect(SetupLocation.vmFolder(in: SetupLocation.vmFolder(in: drive)).path == "/tmp/drive/macWinBoat")
        #expect(SetupLocation.problem(with: FileManager.default.homeDirectoryForCurrentUser) == nil)
        #expect(SetupLocation.problem(with: URL(fileURLWithPath: "/System/macWinBoat")) != nil)
        #expect(SetupLocation.problem(with: URL(fileURLWithPath: "/tmp/" + String(repeating: "x", count: 100))) != nil)
    }
}

@Suite struct StartOverTests {
    @Test func onlyDeletesAnUnfinishedInstall() throws {
        let fm = FileManager.default
        let vm = VM(directory: fm.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        try fm.createDirectory(at: vm.directory, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: vm.directory) }
        try Data("disk".utf8).write(to: vm.diskImage)
        #expect(throws: VM.VMError.self) { try vm.discardUnfinishedInstall() }
        #expect(vm.exists)
        try Data().write(to: vm.installMarker)
        try vm.discardUnfinishedInstall()
        #expect(!vm.exists && !vm.isInstalling)
    }

    @Test func aFailedCreateLeavesNoDisk() {
        let vm = VM(directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
        defer { try? FileManager.default.removeItem(at: vm.directory) }
        let template = URL(fileURLWithPath: VM.firmwareCode).deletingLastPathComponent().appendingPathComponent("edk2-arm-vars.fd")
        #expect(throws: (any Error).self) {
            try vm.create(username: "boat", edition: .pro, driversSource: vm.directory, firmwareVarsTemplate: template.path)
        }
        #expect(!vm.exists)
    }
}

@Suite struct PackagedAppTests {
    @Test func windowsAreMatchedByAppID() throws {
        let json = #"{"apps":[{"name":"Windows Settings","program":"C:\\Windows\\explorer.exe","arguments":"shell:AppsFolder\\p!a","icon":null,"appID":"P!A"}]}"#
        let app = try #require(try AppScan.parse(Data(json.utf8)).first)
        #expect(DockBridge.key(forProgram: app.program, appID: app.appID) == "p!a")
        #expect(DockBridge.key(forProgram: app.program, appID: nil) == #"c:\windows\explorer.exe"#)
    }
}


@Test func keepsTheMacPasswordInTheKeychain() throws {
    #expect(!Secrets.isMacPassword("definitely-not-the-password-\(UUID().uuidString)"))
    let account = "test-\(UUID().uuidString)"
    try Secrets.save("pa$$ word", for: account)
    #expect(try Secrets.load(for: account) == "pa$$ word")
    SecItemDelete([kSecClass as String: kSecClassGenericPassword,
                   kSecAttrService as String: "macWinBoat Windows password",
                   kSecAttrAccount as String: account] as CFDictionary)
}

@Test func remembersTheLoginDelay() throws {
    let old = try JSONDecoder().decode(Settings.self, from: Data(#"{"vmDirectory":"/x"}"#.utf8))
    #expect(old.startWindowsAfterLogin == nil)
    var s = Settings(); s.startWindowsAfterLogin = 60
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("mwb-\(UUID().uuidString).json")
    defer { try? FileManager.default.removeItem(at: url) }
    try s.save(to: url)
    #expect(Settings.load(from: url).startWindowsAfterLogin == 60)
}
