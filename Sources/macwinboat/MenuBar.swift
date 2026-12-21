import AppKit
import MacWinBoatCore
import ServiceManagement

/// The menu bar icon: Windows' state, Start, Shut Down and the app list.
@MainActor
final class MenuBar: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let menu = NSMenu()
    private var tracker = WindowsStateTracker()
    private var updatingApps = false
    private var stopAsked: Date?
    private let setup = SetupWindow()
    /// Gives Windows' memory back to the Mac when it runs short.
    private var balloon: DispatchSourceMemoryPressure?

    static func run() -> Never {
        let app = NSApplication.shared
        let delegate = MenuBar()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        withExtendedLifetime(delegate) { app.run() }
        exit(0)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        balloon = Balloon.follow()
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        showState()
        Task { await poll() }
        startWindowsIfLoggingIn()
        // A drive that isn't connected is no reason to set up Windows again.
        let neverSetUp = Settings.load().vmDirectory == nil && !VM().exists
        if neverSetUp || CommandLine.arguments.contains("--setup") { setup.show() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows: Bool) -> Bool {
        if VM().isInstalling || !VM().exists { setup.show() }
        return false
    }

    @objc private func openSetup() { setup.show() }

    // MARK: Login

    /// Delays offered for starting Windows after logging in, in seconds.
    private static let delays: [(String, Int?)] = [
        ("Don't Start Windows", nil), ("Start Windows Right Away", 0), ("After 30 Seconds", 30),
        ("After 1 Minute", 60), ("After 2 Minutes", 120), ("After 5 Minutes", 300)]

    private func loginMenu() -> NSMenuItem {
        let sub = NSMenu()
        let open = NSMenuItem(title: "Open macWinBoat at Login", action: #selector(toggleOpenAtLogin), keyEquivalent: "")
        open.target = self
        open.state = SMAppService.mainApp.status == .enabled ? .on : .off
        sub.addItem(open)
        sub.addItem(.separator())
        let chosen = Settings.load().startWindowsAfterLogin
        for (index, (title, delay)) in Self.delays.enumerated() {
            let entry = NSMenuItem(title: title, action: #selector(chooseDelay), keyEquivalent: "")
            entry.target = self
            entry.tag = index
            entry.state = delay == chosen ? .on : .off
            sub.addItem(entry)
        }
        let item = NSMenuItem(title: "At Login", action: nil, keyEquivalent: "")
        item.submenu = sub
        return item
    }

    @objc private func toggleOpenAtLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
                // Windows can only start at login if macWinBoat opens then.
                var settings = Settings.load()
                settings.startWindowsAfterLogin = nil
                try settings.save()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch { loginProblem(error) }
    }

    @objc private func chooseDelay(_ sender: NSMenuItem) {
        var settings = Settings.load()
        settings.startWindowsAfterLogin = Self.delays[sender.tag].1
        do {
            try settings.save()
            if settings.startWindowsAfterLogin != nil, SMAppService.mainApp.status != .enabled {
                try SMAppService.mainApp.register()
            }
        } catch { loginProblem(error) }
    }

    private func loginProblem(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "macWinBoat couldn't change its login setting"
        alert.informativeText = "\(error.localizedDescription)\n\nYou can also add macWinBoat in System Settings > General > Login Items."
        NSApp.activate()
        alert.runModal()
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    /// Starts Windows after the chosen delay when macOS opened macWinBoat at login.
    private func startWindowsIfLoggingIn() {
        guard let delay = Settings.load().startWindowsAfterLogin else { return }
        let event = NSAppleEventManager.shared().currentAppleEvent
        let atLogin = event?.eventID == kAEOpenApplication
            && event?.paramDescriptor(forKeyword: keyAEPropData)?.enumCodeValue == keyAELaunchedAsLogInItem
        guard atLogin || ProcessInfo.processInfo.systemUptime < 300 else { return }
        Task {
            try? await Task.sleep(for: .seconds(delay))
            let vm = VM()
            guard vm.exists, !vm.isInstalling, !vm.isRunning else { return }
            work("Windows could not start") { try VM().startInstalled() }
        }
    }

    // MARK: State

    private func poll() async {
        var lastReady = Date.distantPast
        while true {
            // RDP is asked often while waiting for it, rarely once it answers.
            let trustLast = tracker.state == .running && Date().timeIntervalSince(lastReady) < 20
            let seen = await Task.detached { () -> (exists: Bool, running: Bool, ready: Bool) in
                let vm = VM()
                let running = vm.isRunning
                return (vm.exists, running, running && (trustLast || RDPProbe.isReady(port: RDPFile.defaultPort)))
            }.value
            if seen.ready && !trustLast { lastReady = Date() }
            // Updates can hold a shutdown up for long, but then RDP is down. If
            // it still answers after two minutes, Windows ignored the request.
            if let asked = stopAsked, Date().timeIntervalSince(asked) > 120 {
                stopAsked = nil
                if seen.ready { tracker.stopTimedOut() }
            }
            let before = tracker.state
            tracker.update(vmExists: seen.exists, vmRunning: seen.running) { seen.ready }
            if tracker.state != before { showState() }
            try? await Task.sleep(for: .seconds(2))
        }
    }

    private func showState() {
        let symbol = switch tracker.state {
        case .running: "sailboat.fill"
        case .starting, .shuttingDown: "hourglass"
        case .off, .unavailable: "sailboat"
        }
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: tracker.state.title)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.appearsDisabled = tracker.state == .off || tracker.state == .unavailable
        item.button?.toolTip = tracker.state.title
        rebuild()
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) { rebuild() }

    private func rebuild() {
        menu.removeAllItems()
        add(tracker.state.title, nil)
        menu.addItem(.separator())
        add("Start Windows", tracker.state == .off ? #selector(startWindows) : nil)
        add("Shut Down Windows…", tracker.state == .running ? #selector(shutDown) : nil)
        menu.addItem(.separator())
        for app in Launchers().installed() {
            let entry = add(app.deletingPathExtension().lastPathComponent,
                            tracker.state == .unavailable || tracker.state == .shuttingDown ? nil : #selector(openApp))
            entry.representedObject = app
            let icon = NSWorkspace.shared.icon(forFile: app.path)
            icon.size = NSSize(width: 16, height: 16)
            entry.image = icon
        }
        menu.addItem(.separator())
        add(updatingApps ? "Updating App List…" : "Update App List",
            updatingApps || tracker.state != .running ? nil : #selector(updateApps))
        menu.addItem(loginMenu())
        add("Set Up Windows…", #selector(openSetup))
        add("Quit Menu", #selector(quit)).toolTip = "Windows keeps running"
    }

    @discardableResult
    private func add(_ title: String, _ action: Selector?) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
        entry.target = self
        entry.isEnabled = action != nil
        menu.addItem(entry)
        return entry
    }

    // MARK: Actions

    @objc private func startWindows() {
        // An unfinished installation continues in setup, with its disc.
        if VM().isInstalling { setup.show(); return }
        work("Windows could not start") { try VM().startInstalled() }
    }

    @objc private func shutDown() {
        let alert = NSAlert()
        alert.messageText = "Shut down Windows?"
        alert.informativeText = "All open Windows apps will close. Save your work first."
        alert.addButton(withTitle: "Shut Down")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        work("Windows could not shut down", { try VM().stop() }) {
            self.stopAsked = Date()
            self.tracker.requestedStop()
            self.showState()
        }
    }

    @objc private func openApp(_ sender: NSMenuItem) {
        guard let app = sender.representedObject as? URL else { return }
        NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func updateApps() {
        updatingApps = true
        work("The app list could not be updated", { _ = try syncApps() }, always: { self.updatingApps = false })
    }

    @objc private func quit() { NSApp.terminate(nil) }

    /// Runs blocking work off the main thread and shows an alert if it fails.
    private func work(_ failure: String, _ body: @escaping @Sendable () throws -> Void,
                      always: @escaping @MainActor () -> Void = {}, done: @escaping @MainActor () -> Void = {}) {
        Task {
            let result = await Task.detached { Result { try body() } }.value
            always()
            switch result {
            case .success: done()
            case .failure(let error):
                let alert = NSAlert()
                alert.messageText = failure
                alert.informativeText = "\(error)"
                NSApp.activate()
                alert.runModal()
            }
        }
    }
}
