import AppKit
import MacWinBoatCore

/// The state behind the setup window. Nothing is written to disk before
/// `install()`, except a driver download the user asks for.
@MainActor
final class SetupModel: ObservableObject {
    enum Page: Int, CaseIterable {
        case requirements, location, windows, options, install, done

        var title: String {
            switch self {
            case .requirements: "Welcome to macWinBoat"
            case .location: "Where should Windows live?"
            case .windows: "Choose your Windows disc"
            case .options: "Ready to go"
            case .install: "Setting up Windows"
            case .done: "Windows is ready"
            }
        }
    }

    @Published var page = Page.requirements
    /// Shown on the current page; cleared when moving on.
    @Published var problem: String?
    @Published var busy: String?

    @Published var missing: [String] = []
    @Published var folder: URL
    @Published var windows: WindowsISO?
    /// The user's own product key; optional unless the disc's edition has no generic one.
    @Published var productKey = ""
    @Published var drivers: URL?
    @Published var downloaded: Double?
    @Published var acceptsLicense = false
    @Published var sharesHome = false
    /// Windows signs in with the Mac's password (checked, kept in the Keychain).
    @Published var usesMacPassword = true
    @Published var macPassword = ""

    @Published var step = ""
    @Published var screen: NSImage?
    @Published var started: Date?
    @Published var launcherCount = 0

    private var download: URLSessionDownloadTask?
    private var downloadProgress: NSKeyValueObservation?

    init() {
        folder = Paths.vmDirectory
        sharesHome = Settings.load().sharedFolder != nil
        checkRequirements()
        findDrivers()
    }

    var vm: VM { VM(directory: folder) }
    var alreadyInstalled: Bool { vm.exists && !vm.isInstalling }
    var folderProblem: String? { SetupLocation.problem(with: folder) }
    var freeGB: Int { Int(SetupLocation.freeBytes(at: folder) >> 30) }
    var homebrew: String? { Doctor().homebrew }
    var isWorking: Bool { busy != nil || downloaded != nil }

    var canContinue: Bool {
        guard !isWorking else { return false }
        return switch page {
        case .requirements: missing.isEmpty
        case .location: folderProblem == nil
        case .windows: windows.map { !$0.with(key: productKey).needsKey } == true && drivers != nil
        case .options: alreadyInstalled || (acceptsLicense && (!usesMacPassword || !macPassword.isEmpty))
        case .install: false
        case .done: true
        }
    }

    // MARK: Moving between pages

    /// Picks up an installation that was still going when the window closed.
    func resumeIfInstalling() {
        guard vm.exists, vm.isInstalling, page != .install else { return }
        page = .install
        follow()
    }

    func next() {
        problem = nil
        switch page {
        case .requirements: page = .location
        case .location: page = alreadyInstalled ? .options : .windows
        case .windows: page = .options
        case .options: install()
        case .install, .done: break
        }
    }

    func back() {
        problem = nil
        switch page {
        case .location: page = .requirements
        case .windows: page = .location
        case .options: page = alreadyInstalled ? .location : .windows
        case .requirements, .install, .done: break
        }
    }

    // MARK: Requirements

    func checkRequirements() {
        problem = nil
        missing = Doctor().missingPackages
    }

    func installRequirements() {
        guard let brew = homebrew else { return }
        let packages = missing
        work("Installing \(packages.joined(separator: ", ")). This can take several minutes…") {
            try VM().run(brew, ["install"] + packages)
        } done: { self.checkRequirements() }
    }

    // MARK: Location

    func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.prompt = "Use This Folder"
        panel.message = "Windows gets a folder named macWinBoat in the place you pick."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        folder = SetupLocation.vmFolder(in: url)
        findDrivers()
    }

    // MARK: Discs

    private var downloadedDrivers: URL { folder.appendingPathComponent("iso/virtio-win.iso") }

    private func findDrivers() {
        if drivers == nil, FileManager.default.fileExists(atPath: downloadedDrivers.path) { drivers = downloadedDrivers }
    }

    private func chooseDisc(_ message: String) -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.init(filenameExtension: "iso")!]
        panel.message = message
        return panel.runModal() == .OK ? panel.url : nil
    }

    func chooseWindows() {
        guard let url = chooseDisc("Pick the \(Platform.host.windowsName) disc image (.iso) you downloaded.") else { return }
        useWindows(url)
    }

    func useWindows(_ url: URL) {
        windows = nil
        work("Looking at \(url.lastPathComponent)…") { try WindowsISO.inspect(url) } done: { self.windows = $0 }
    }

    func chooseDrivers() {
        guard let url = chooseDisc("Pick the virtio-win driver disc image (.iso).") else { return }
        work("Looking at \(url.lastPathComponent)…") { try DriverDisc.check(url) } done: { self.drivers = url }
    }

    func downloadDrivers() {
        problem = nil
        downloaded = 0
        let target = downloadedDrivers
        let task = URLSession.shared.downloadTask(with: DriverDisc.download) { file, response, error in
            // The file is gone when this returns, so check and move it here.
            let result = Result {
                if let error { throw error }
                guard let file, (response as? HTTPURLResponse)?.statusCode == 200 else {
                    throw VM.VMError.failed("The driver download failed. Try again later.")
                }
                try DriverDisc.verifyDownload(file)
                let fm = FileManager.default
                try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                if fm.fileExists(atPath: target.path) { try fm.removeItem(at: target) }
                try fm.moveItem(at: file, to: target)
            }
            DispatchQueue.main.async {
                self.downloaded = nil
                switch result {
                case .success: self.drivers = target
                case .failure(let error):
                    if (error as? URLError)?.code != .cancelled { self.problem = Self.text(error) }
                }
            }
        }
        downloadProgress = task.progress.observe(\.fractionCompleted) { progress, _ in
            let fraction = progress.fractionCompleted
            DispatchQueue.main.async { if self.downloaded != nil { self.downloaded = fraction } }
        }
        download = task
        task.resume()
    }

    func cancelDownload() { download?.cancel() }

    // MARK: Installing

    private func install() {
        let vm = self.vm
        if VM().directory != folder, VM().isRunning {
            problem = "Another Windows is running. Shut it down first."
            return
        }
        let fresh = !vm.exists
        page = .install
        step = "Preparing the disk…"
        started = Date()
        let (windows, drivers, home) = (self.windows?.with(key: productKey), self.drivers, sharesHome)
        let password = fresh && usesMacPassword ? macPassword : nil
        Task {
            do {
                try await Task.detached {
                    var settings = Settings.load()
                    settings.vmDirectory = vm.directory.path
                    if !home {
                        settings.sharedFolder = nil
                    } else if settings.sharedFolder == nil {
                        settings.sharedFolder = FileManager.default.homeDirectoryForCurrentUser.path
                    }
                    if fresh {
                        guard let windows, let drivers else { throw VM.VMError.missing("the discs") }
                        if let password, !Secrets.isMacPassword(password) {
                            throw VM.VMError.failed("That isn't the password of your Mac account. Go back and type it again.")
                        }
                        let template = VM.firmwareVarsTemplate
                        try DiskImage.mounted(drivers) { disc in
                            try vm.create(username: "boat", password: password, edition: windows.edition, driversSource: disc,
                                          firmwareVarsTemplate: template)
                        }
                        try Data().write(to: vm.installMarker)
                        try settings.save()
                        // In a window, so the install can be watched (and helped).
                        try vm.startInstaller(iso: windows.url.path, headless: false)
                    } else {
                        try settings.save()
                    }
                }.value
                follow()
            } catch { failed(error) }
        }
    }

    /// Waits for the installer to finish, then connects for the first time.
    func follow() {
        problem = nil
        let vm = self.vm
        if started == nil { started = Date() }
        Task {
            // A sleeping Mac would pause the installation.
            let awake = ProcessInfo.processInfo.beginActivity(options: [.idleSystemSleepDisabled, .userInitiated],
                                                              reason: "Installing Windows")
            defer { ProcessInfo.processInfo.endActivity(awake) }
            do {
                // The installer powers Windows off when it is done.
                while vm.isInstalling, vm.isRunning {
                    step = "Windows is installing itself in its own window. It restarts a few times; you don't need to do anything. Closing that window stops the installation."
                    screen = await Task.detached { Self.screenshot(of: vm) }.value ?? screen
                    try await Task.sleep(for: .seconds(4))
                }
                screen = nil
                // QEMU quit before Windows was on the disk: say why, don't go on.
                if vm.isInstalling, !vm.hasWindows {
                    throw VM.VMError.failed("The installer stopped before Windows was installed. Choose Start Over to try again. From qemu.log:\n\(vm.logTail())")
                }
                step = "Starting Windows and adding its apps to your Mac…"
                launcherCount = try await Task.detached { () -> Int in
                    let count = try syncApps().written.count
                    try? FileManager.default.removeItem(at: vm.installMarker)
                    // It holds the password in plain text and is only needed to install.
                    try? FileManager.default.removeItem(at: vm.answerISO)
                    return count
                }.value
                page = .done
            } catch { failed(error) }
        }
    }

    func startOver() {
        let alert = NSAlert()
        alert.messageText = "Start the installation over?"
        alert.informativeText = "This permanently deletes the unfinished Windows in \(folder.path)."
        alert.addButton(withTitle: "Start Over")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let vm = self.vm
        work("Deleting the unfinished Windows…") { try vm.discardUnfinishedInstall() } done: {
            self.started = nil
            self.screen = nil
            self.page = .windows
        }
    }

    private func failed(_ error: Error) {
        problem = Self.text(error)
        // Nothing was created, so the choices can be changed.
        if !vm.exists { page = .options }
    }

    nonisolated private static func screenshot(of vm: VM) -> NSImage? {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("macwinboat-screen-\(UUID().uuidString).png")
        defer { try? FileManager.default.removeItem(at: file) }
        guard (try? vm.qmp().screenshot(to: file.path)) != nil, let data = try? Data(contentsOf: file) else { return nil }
        return NSImage(data: data)
    }

    // MARK: Helpers

    private static func text(_ error: Error) -> String {
        (error as? VM.VMError)?.description ?? error.localizedDescription
    }

    /// Runs slow work off the main thread, with a message while it lasts.
    private func work<T: Sendable>(_ message: String, _ body: @escaping @Sendable () throws -> T,
                                   done: @escaping @MainActor (T) -> Void) {
        problem = nil
        busy = message
        Task {
            let result = await Task.detached { Result { try body() } }.value
            busy = nil
            switch result {
            case .success(let value): done(value)
            case .failure(let error): problem = Self.text(error)
            }
        }
    }
}
