import MacWinBoatCore
import SwiftUI

/// The setup window: one page per decision, then the installation.
struct SetupView: View {
    @ObservedObject var model: SetupModel
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(model.page.title).font(.title.bold()).padding(.bottom, 16)
            page
            Spacer(minLength: 12)
            status
            Divider().padding(.vertical, 12)
            footer
        }
        .padding(24)
        .frame(width: 600, height: 500)
    }

    @ViewBuilder private var page: some View {
        switch model.page {
        case .requirements: requirements
        case .location: location
        case .windows: discs
        case .options: options
        case .install: installing
        case .done: done
        }
    }

    // MARK: Pages

    private var requirements: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("macWinBoat runs Windows in the background and shows each Windows app in its own Mac window. This sets it up step by step.")
            ForEach([("qemu", "QEMU", "runs Windows"), ("swtpm", "swtpm", "the security chip Windows 11 asks for"),
                     ("freerdp", "FreeRDP", "shows Windows apps as Mac windows"),
                     ("samba", "Samba", "lets Windows apps use your Mac files")], id: \.0) { package, name, purpose in
                let found = !model.missing.contains(package)
                Label {
                    Text("\(Text(name).bold()): \(purpose)\(found ? "" : " (missing)")")
                } icon: {
                    Image(systemName: found ? "checkmark.circle.fill" : "xmark.circle.fill").foregroundStyle(found ? .green : .red)
                }
            }
            if !model.missing.isEmpty {
                if model.homebrew != nil {
                    HStack {
                        Button("Install with Homebrew") { model.installRequirements() }
                        Button("Check Again") { model.checkRequirements() }
                    }.disabled(model.isWorking)
                } else {
                    Text("The missing programs come from Homebrew, a free installer for Mac tools. Install it first, then check again.")
                    HStack {
                        Link("Get Homebrew", destination: URL(string: "https://brew.sh")!)
                        Button("Check Again") { model.checkRequirements() }
                    }
                }
            }
        }
    }

    private var location: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Windows takes about 30 GB at first and can grow to 64 GB. An external drive works, as long as it stays connected while Windows runs.")
            GroupBox {
                HStack {
                    Image(systemName: "folder.fill").foregroundStyle(.tint)
                    VStack(alignment: .leading) {
                        Text(model.folder.path).lineLimit(1).truncationMode(.middle)
                        Text("\(model.freeGB) GB free").font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Choose…") { model.chooseFolder() }
                }.padding(6)
            }
            if let problem = model.folderProblem {
                warning(problem)
            } else if model.alreadyInstalled {
                Label("Windows is already installed here. Setup keeps it and only refreshes your apps and settings.",
                      systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            } else if model.freeGB < 64 {
                warning("Less than 64 GB is free here. Windows could run out of space.")
            }
        }
    }

    private var discs: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Download a \(Platform.host.windowsName) disc image from Microsoft, then pick the file here.")
            HStack(spacing: 16) {
                Link("Windows 11 Pro", destination: Platform.host.proDownload)
                Link("Windows 11 LTSC, 90-day trial", destination: URL(string: "https://www.microsoft.com/evalcenter/evaluate-windows-11-iot-enterprise-ltsc")!)
            }
            Text("Any Windows 10 or 11 disc works, and Windows Server too. macWinBoat installs Pro when the disc has it; Home can't show its apps on the Mac.")
                .font(.callout).foregroundStyle(.secondary)
            disc("Windows", found: model.windows.map { "\($0.title) (\($0.url.lastPathComponent))" }, missing: "No disc chosen") {
                Button("Choose…") { model.chooseWindows() }.disabled(model.busy != nil)
            }
            if let windows = model.windows {
                HStack {
                    Text("Product key").frame(width: 90, alignment: .leading)
                    TextField(windows.needsKey ? "Needed for this edition" : "Optional; you can also add it later in Windows",
                              text: $model.productKey)
                        .textFieldStyle(.roundedBorder).frame(maxWidth: 330)
                }
            }
            disc("Drivers", found: model.drivers?.lastPathComponent,
                 missing: "Windows needs these to use the network (877 MB, from the Fedora project)") {
                if let fraction = model.downloaded {
                    ProgressView(value: fraction).frame(width: 110)
                    Button("Cancel") { model.cancelDownload() }
                } else {
                    if model.drivers == nil { Button("Download") { model.downloadDrivers() }.disabled(model.isWorking) }
                    Button("Choose…") { model.chooseDrivers() }.disabled(model.isWorking)
                }
            }
        }
    }

    private var options: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(model.alreadyInstalled
                ? "Setup will start Windows if needed and refresh the apps on your Mac. Your Windows stays as it is."
                : "Setup will install \(model.windows?.title ?? "Windows") in \(model.folder.path). You can keep using your Mac while it runs.")
            Toggle(isOn: $model.sharesHome) {
                VStack(alignment: .leading) {
                    Text("Let Windows apps use my Mac files")
                    Text("Shares your home folder, without hidden files, Library and Applications. Files deleted from Windows may not go to the Trash.")
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            if !model.alreadyInstalled {
                Toggle(isOn: $model.usesMacPassword) {
                    VStack(alignment: .leading) {
                        Text("Use my Mac password for Windows")
                        Text("Windows' account (boat) gets the same password as your Mac account, so you can always sign in. It is kept in your Keychain.")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                }
                if model.usesMacPassword {
                    SecureField("Mac password", text: $model.macPassword).frame(maxWidth: 260)
                }
                Toggle(isOn: $model.acceptsLicense) {
                    VStack(alignment: .leading) {
                        Text("I accept Microsoft's license terms for Windows")
                        Link("Read the terms", destination: URL(string: "https://www.microsoft.com/useterms")!).font(.callout)
                    }
                }
            }
        }
    }

    private var installing: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                if model.problem == nil { ProgressView().controlSize(.small) }
                Text(model.problem == nil ? model.step : "Setup stopped.")
            }
            if let screen = model.screen {
                Image(nsImage: screen).resizable().scaledToFit().frame(maxWidth: .infinity, maxHeight: 240)
                    .clipShape(RoundedRectangle(cornerRadius: 8)).accessibilityLabel("The Windows screen")
            }
            if model.problem == nil {
                HStack(spacing: 4) {
                    if let started = model.started { Text("Running for"); Text(started, style: .timer).monospacedDigit() }
                }.foregroundStyle(.secondary)
                Text("You can close this window. Setup continues, and the menu bar icon brings the window back.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }

    private var done: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("\(model.launcherCount) Windows apps are on your Mac.", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
            Text("Open them from Spotlight, or drag them from the apps folder to the Dock.")
            Text("The sailboat in the menu bar starts and shuts down Windows. After you install a program in Windows, choose Update App List there.")
            Button("Show Windows Apps in Finder") { NSWorkspace.shared.open(Paths.launchersDirectory) }
        }
    }

    // MARK: Parts

    private func disc(_ name: String, found: String?, missing: String, @ViewBuilder buttons: () -> some View) -> some View {
        GroupBox {
            HStack {
                Image(systemName: found == nil ? "opticaldisc" : "checkmark.circle.fill")
                    .foregroundStyle(found == nil ? Color.secondary : .green)
                VStack(alignment: .leading) {
                    Text(name).bold()
                    Text(found ?? missing).font(.callout).foregroundStyle(.secondary).lineLimit(2)
                }
                Spacer()
                buttons()
            }.padding(6)
        }
    }

    private func warning(_ text: String) -> some View {
        Label { Text(text) } icon: { Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange) }
    }

    @ViewBuilder private var status: some View {
        if let busy = model.busy {
            HStack { ProgressView().controlSize(.small); Text(busy) }
        } else if let problem = model.problem {
            ScrollView { warning(problem).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading) }
                .frame(maxHeight: 80).fixedSize(horizontal: false, vertical: true)
        }
    }

    private var footer: some View {
        HStack {
            if [.location, .windows, .options].contains(model.page) {
                Button("Back") { model.back() }.disabled(model.isWorking)
            }
            Spacer()
            switch model.page {
            case .install:
                if model.problem != nil {
                    if model.vm.isInstalling { Button("Start Over…") { model.startOver() } }
                    Button("Try Again") { model.follow() }
                }
                Button("Close Window", action: close)
            case .done:
                Button("Done", action: close).keyboardShortcut(.defaultAction)
            default:
                Button(model.page != .options ? "Continue" : model.alreadyInstalled ? "Finish" : "Install Windows") { model.next() }
                    .keyboardShortcut(.defaultAction).disabled(!model.canContinue)
            }
        }
    }
}

/// Owns the setup window inside the menu bar app.
@MainActor
final class SetupWindow: NSObject, NSWindowDelegate {
    private var window: NSWindow?
    // Kept when the window closes, so that an installation goes on.
    private var model: SetupModel?

    func show() {
        if model == nil || model?.page == .done { model = SetupModel() }
        guard let model else { return }
        if window == nil {
            let new = NSWindow(contentViewController: NSHostingController(
                rootView: SetupView(model: model) { [weak self] in self?.window?.close() }))
            new.title = "macWinBoat Setup"
            new.styleMask = [.titled, .closable, .miniaturizable]
            new.isReleasedWhenClosed = false
            new.delegate = self
            new.center()
            window = new
        }
        model.resumeIfInstalling()
        // A menu bar app has no Dock icon, which makes its windows easy to lose.
        NSApp.setActivationPolicy(.regular)
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    func windowWillClose(_ notification: Notification) {
        window = nil
        if model?.page != .install { model = nil }
        NSApp.setActivationPolicy(.accessory)
    }
}
