# macWinBoat architecture

## How WinBoat does it (Linux)

WinBoat is an Electron app. It runs Windows in a VM inside a Docker or Podman
container (the `dockur/windows` image), runs a small "guest server" inside
Windows to list installed apps and report status, and shows each Windows app
as its own Linux window using FreeRDP 3 with the RDP RemoteApp protocol
(MS-RDPERP, called "RAIL" in FreeRDP).

## What changes on macOS

| Concern | Linux / WinBoat | macOS / macWinBoat |
|---|---|---|
| Hypervisor | KVM inside a container | QEMU with Apple's Hypervisor.framework (`-accel hvf`) |
| Guest OS | Windows x64 | Apple silicon: Windows 11 on Arm (it can't run x64 Windows natively; Windows' own x64 emulation runs x64 apps). Intel Macs: Windows 11 x64 on a q35 PC (see `Platform.swift`) |
| Install media | Downloaded by the container | Microsoft's official Windows 11 ISO for the Mac's processor |
| Container | Docker / Podman | None. Docker Desktop on macOS is itself a VM, so nesting adds nothing. macWinBoat drives QEMU directly. |
| App windows | FreeRDP RemoteApp on X11/Wayland | FreeRDP RemoteApp (xfreerdp through XQuartz first, a native client later) |

Apple's Virtualization.framework does not officially support Windows guests,
so QEMU + HVF (the same stack UTM uses) is the starting point.

## Components

1. **VM manager** (`MacWinBoatCore.QEMUConfig`). Builds and runs the QEMU
   command line: `virt` machine, `-cpu host -accel hvf`, EDK2 UEFI firmware,
   virtio disk and network, a software TPM (`swtpm`) because Windows 11
   requires one, and RDP forwarded to `127.0.0.1` only.
2. **Unattended install**. An `autounattend.xml` that enables RDP and
   RemoteApp (`fDisabledAllowList`), creates a local user, installs the
   virtio drivers and the guest agent.
3. **Guest agent** (inside Windows). Small HTTP service on localhost that
   lists installed apps with their icons, reports health, and can launch
   things. Equivalent to WinBoat's guest server.
4. **App launcher** (`MacWinBoatCore.AppSession` + FreeRDP). Desktop Windows
   allows one active session, so a second RDP connection disconnects the
   first. All apps therefore share one connection: the first `open` starts
   FreeRDP with `/app:...,command-pipe`, and later ones are sent to its FIFO
   as JSON. Each app still gets its own Mac window. macOS would show one
   Dock icon for all of them; item 8 gives each app its own. Windows blocks launches while an administrator prompt is up.
5. **Launchers** (`AppScan`, `Launchers`). `macwinboat sync-apps` runs a
   PowerShell script in the shared session that reads the Start Menu and
   extracts icons. It answers through a folder Windows sees as
   `\\tsclient\macwinboat`, a folder used only for this. Each app
   becomes a small `.app` in `~/Applications/macWinBoat`, which Spotlight and
   the Dock can use. Launchers hand over to one helper app, which starts the VM
   if needed, waits for RDP and opens the program. Run `sync-apps` again after
   installing or removing Windows programs.
6. **Menu bar icon** (`MenuBar`, `WindowsStateTracker`). `macwinboat menu-bar`
   installs `~/Applications/macWinBoat.app`, which shows whether Windows is
   off, starting, running or shutting down, with Start, Shut Down and the app
   list. A launcher that has to start Windows also shows the icon. Quitting it
   leaves Windows running.
7. **Shared folder** (`SharedFolder`). `macwinboat share-folder PATH` gives
   Windows a Mac folder as `\\tsclient\Mac`; nothing is shared by default. The
   home folder isn't shared directly: Windows gets a read-only folder of links
   to its visible items, without hidden files, links, Library, Applications or
   the folder with the VM. What Windows does at the top level is redirected to the
   home folder itself (`HomeShare.c`, inside FreeRDP), which refuses any name
   that exists there without a link. Inside those items Windows can read, change and
   delete, and links or hidden files deeper down are reachable.
8. **Dock icons** (`DockBridge`, `DockApp`). One FreeRDP process owns every
   window, and macOS gives a process one Dock icon. So FreeRDP is hidden from
   the Dock, and a launcher stays open as the Dock icon while its Windows app
   has windows. `DockBridge` is a library loaded into FreeRDP. It asks Windows
   which program owns each window, reports that to the launchers, and raises or
   closes windows when a launcher asks. Programs without a launcher get a Dock
   app in `~/Library/Application Support/macWinBoat/dock`. It is built against
   Homebrew's FreeRDP 3 headers, so rebuild after a FreeRDP upgrade.
   Packaged apps (Settings, Windows Security) have no Start Menu shortcut and
   share one frame program, so they are listed with `Get-StartApps`, opened
   through `shell:AppsFolder` and matched to their windows by app id.
9. **Mac folder** (`FileSharing`). The chosen folder is served by Samba as
   `\\10.0.2.4\Mac` and gets a drive letter, normally M:. QEMU starts one Samba
   per connection (`guestfwd=...-cmd:`), so no port is open on the Mac. A macOS
   sandbox profile denies the home folder's hidden items, `Library`,
   `Applications` and the VM. Windows signs in with its own account. Remote
   desktop's drive sharing (`\\tsclient\Mac`) took 3 to 6 MB/s for writes,
   because Windows splits files into 1600-byte pieces; it is still used when
   Samba is missing or doesn't answer. Samba's database lives outside the home
   folder, where the sandbox can't hide it from Samba.
10. **Setup window** (`SetupModel`, `SetupView`, `SetupMedia`). Runs in the menu
   bar app. It reads the edition and processor type from the disc image, checks
   the driver download against a fixed checksum, and follows the installer
   through screenshots. A file named `installing` marks an unfinished install,
   so setup can resume it or, only then, delete it and start over.

## Milestones

1. `macwinboat doctor` checks the host, and `macwinboat qemu-args` prints a
   working QEMU command. (Done in the first scaffold.)
2. Boot the Windows 11 Arm ISO headless and finish an unattended install.
3. Connect with FreeRDP RemoteApp and open Notepad as a Mac window.
4. Guest agent: list apps, generate Mac launchers.
5. Menu bar app with VM start/stop and an app list.
