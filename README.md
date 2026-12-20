# macWinBoat

Run Windows apps seamlessly on macOS.

macWinBoat aims to be a macOS counterpart to [WinBoat](https://github.com/TibixDev/winboat): it runs Windows inside a managed virtual machine and shows individual Windows applications as native-feeling windows on the Mac desktop, so you can launch and use them without dealing with a full VM desktop.

## Goals

- Manage a Windows VM in the background (create, start, stop, update).
- Show individual Windows apps as their own macOS windows.
- Launch Windows apps from the Dock, Launchpad, or Spotlight.
- Share files and the clipboard between macOS and Windows.

## Status

Windows installs unattended, and its apps open as Mac windows from launchers in `~/Applications/macWinBoat`, several at a time.

## How it works

Windows 11 on Arm runs headless in QEMU with Apple's Hypervisor.framework,
and each Windows app is shown as its own Mac window through RDP RemoteApp.
See [docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) for the design and milestones.

## Set it up

You need an Apple silicon Mac, [Homebrew](https://brew.sh), Xcode's command line
tools and about 64 GB of free space.

```bash
brew install freerdp samba
swift build
.build/debug/macwinboat setup
```

`setup` opens a window that installs the other requirements, asks where Windows
should live and which disc to use, installs Windows by itself and adds its apps
to your Mac. It also puts a sailboat in the menu bar that starts and shuts down
Windows. If Windows is already installed, setup keeps it.

## Other commands

```bash
.build/debug/macwinboat doctor        # check this Mac
.build/debug/macwinboat sync-apps     # Mac launchers for the Windows apps
.build/debug/macwinboat share-folder ~  # let Windows apps use your Mac files
.build/debug/macwinboat menu-bar      # menu bar icon: status, start, shut down
.build/debug/macwinboat qemu-args     # print the VM's QEMU command
.build/debug/macwinboat rdp-file --user boat --program 'C:\Windows\System32\notepad.exe'
swift test
```
