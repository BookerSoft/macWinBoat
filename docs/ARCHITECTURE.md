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
| Guest OS | Windows x64 | Windows 11 on Arm (Apple Silicon can't run x64 Windows natively; Windows' own x64 emulation runs x64 apps) |
| Install media | Downloaded by the container | Microsoft's official Windows 11 Arm64 ISO |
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
   as JSON. Each app still gets its own Mac window. Because it is one Mac
   process, macOS shows one name ("macWinBoat") for all of them in the Dock
   and menu bar. Windows blocks launches while an administrator prompt is up.
5. **Launchers** (`AppScan`, `Launchers`). `macwinboat sync-apps` runs a
   PowerShell script in the shared session that reads the Start Menu and
   extracts icons. It answers through a folder Windows sees as
   `\\tsclient\macwinboat`, the only Mac folder shared with it. Each app
   becomes a small `.app` in `~/Applications/macWinBoat`, which Spotlight and
   the Dock can use. Launchers hand over to one helper app, which starts the VM
   if needed, waits for RDP and opens the program. Run `sync-apps` again after
   installing or removing Windows programs.
6. **Mac integration** (later). Menu bar app, generated `.app` shims so
   Windows apps appear in Launchpad, Spotlight and the Dock, shared folder
   (`~/` mounted in Windows), clipboard and audio.

## Milestones

1. `macwinboat doctor` checks the host, and `macwinboat qemu-args` prints a
   working QEMU command. (Done in the first scaffold.)
2. Boot the Windows 11 Arm ISO headless and finish an unattended install.
3. Connect with FreeRDP RemoteApp and open Notepad as a Mac window.
4. Guest agent: list apps, generate Mac launchers.
5. Menu bar app with VM start/stop and an app list.

## Host notes (Joshua's Mac, 2026-12-16)

- Apple M1 Pro, 16 GB RAM, macOS 26.7.
- QEMU 11.0 installed with EDK2 aarch64 firmware. XQuartz installed.
- FreeRDP 3.34 (`sdl-freerdp` and `xfreerdp`, both accept `/app`) and swtpm
  installed with Homebrew.
- The VM lives on `/Volumes/Data1/macWinBoat` (APFS, about 219 GB free), set
  with `macwinboat set-vm-dir`. It is a removable SD-card volume, so it must
  stay mounted while the VM runs, and disk speed may be lower than the
  internal SSD.
