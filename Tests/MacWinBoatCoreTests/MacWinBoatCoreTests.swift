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
        config.virtioDriversISO = "/iso/virtio.iso"
        config.tpmSocket = "/vm/tpm.sock"
        let joined = config.arguments.joined(separator: " ")
        #expect(joined.contains("file=/iso/win.iso"))
        #expect(joined.contains("file=/iso/virtio.iso"))
        #expect(joined.contains("tpm-tis-device"))
    }

    @Test func headlessTurnsDisplayOff() {
        #expect(base.arguments.contains("none"))
        var withDisplay = base
        withDisplay.headless = false
        #expect(!withDisplay.arguments.contains("-display"))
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
