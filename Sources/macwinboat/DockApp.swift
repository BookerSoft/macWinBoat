import AppKit
import MacWinBoatCore

/// A launcher while its Windows app is open: the app's icon in the Dock.
///
/// The windows belong to the FreeRDP client, which reports them through
/// DockBridge. Clicking the Dock icon raises them, Quit closes them, and the
/// icon goes away with the last window.
@MainActor
final class DockApp: NSObject, NSApplicationDelegate {
    private let program: String
    private let launch: () throws -> Process
    private let attached: Bool
    private var windowCount = 0
    private var hadWindows = false
    private var launching = false
    private var client: NSRunningApplication?
    private var clientExit: DispatchSourceProcess?
    private var giveUp: DispatchWorkItem?

    /// - Parameter attached: started for windows that are already open.
    static func run(program: String, appID: String?, attached: Bool, launch: @escaping () throws -> Process) -> Never {
        let app = NSApplication.shared
        let delegate = DockApp(program: program, appID: appID, attached: attached, launch: launch)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }

    private init(program: String, appID: String?, attached: Bool, launch: @escaping () throws -> Process) {
        self.program = DockBridge.key(forProgram: program, appID: appID)
        self.attached = attached
        self.launch = launch
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        let menu = NSMenu(), appMenu = NSMenu(), item = NSMenuItem()
        appMenu.addItem(withTitle: "New Window", action: #selector(newWindow), keyEquivalent: "n").target = self
        appMenu.addItem(withTitle: "Quit", action: #selector(NSApplication.terminate), keyEquivalent: "q")
        item.submenu = appMenu
        menu.addItem(item)
        NSApp.mainMenu = menu

        DistributedNotificationCenter.default().addObserver(
            self, selector: #selector(stateChanged), name: DockBridge.state, object: nil, suspensionBehavior: .deliverImmediately)
        if attached { quitUnlessWindows(after: 5) } else { newWindow() }
        post(DockBridge.query)
    }

    // MARK: Windows

    @objc private func stateChanged(_ note: Notification) {
        guard let apps = note.userInfo?["apps"] as? [String: Int], let pid = note.userInfo?["pid"] as? pid_t else { return }
        watch(pid)
        let before = windowCount
        windowCount = apps[program] ?? 0
        if windowCount > 0 {
            giveUp?.cancel()
            hadWindows = true
            // The windows of a background app open behind the active one.
            if before == 0, NSApp.isActive { raise() }
        } else if hadWindows, !launching {
            // Some programs close a splash window before showing the real one.
            if before > 0 { quitUnlessWindows(after: 2) }
        }
    }

    /// When the connection ends, no more reports come.
    private func watch(_ pid: pid_t) {
        guard client?.processIdentifier != pid, let running = NSRunningApplication(processIdentifier: pid) else { return }
        client = running
        clientExit?.cancel()
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.windowCount = 0
                if !self.launching { self.quitUnlessWindows(after: 5) }
            }
        }
        source.resume()
        clientExit = source
    }

    private func quitUnlessWindows(after seconds: TimeInterval) {
        giveUp?.cancel()
        let work = DispatchWorkItem { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.windowCount == 0, !self.launching else { return }
                exit(0)
            }
        }
        giveUp = work
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: work)
    }

    private func raise() {
        guard windowCount > 0 else { return }
        client?.activate(from: .current, options: [])
        post(DockBridge.raise)
    }

    private func post(_ name: Notification.Name) {
        DistributedNotificationCenter.default().postNotificationName(
            name, object: nil, userInfo: ["program": program], deliverImmediately: true)
    }

    // MARK: Dock

    func applicationDidBecomeActive(_ notification: Notification) { raise() }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if windowCount > 0 { raise() } else if !launching { newWindow() }
        return false
    }

    func applicationDockMenu(_ sender: NSApplication) -> NSMenu? {
        let menu = NSMenu()
        menu.addItem(withTitle: "New Window", action: #selector(newWindow), keyEquivalent: "").target = self
        return menu
    }

    /// Starts the Windows program (again). The helper reports any failure.
    @objc private func newWindow() {
        launching = true
        do {
            let helper = try launch()
            helper.terminationHandler = { _ in
                DispatchQueue.main.async {
                    self.launching = false
                    // The program is started; its first window can take a while.
                    self.quitUnlessWindows(after: 20)
                }
            }
            try helper.run()
        } catch {
            fail("\(error)")
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // Never hold up a logout, restart or shutdown of the Mac.
        let reason = NSAppleEventManager.shared().currentAppleEvent?.attributeDescriptor(forKeyword: kAEQuitReason)
        guard windowCount > 0, reason == nil else { return .terminateNow }
        post(DockBridge.close)
        return .terminateCancel
    }
}
