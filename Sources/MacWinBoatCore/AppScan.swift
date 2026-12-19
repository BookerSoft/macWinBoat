import Foundation

/// One program from the Windows Start Menu.
public struct WindowsApp: Codable, Sendable, Equatable {
    public var name: String
    public var program: String
    public var arguments: String
    /// PNG file name in the shared folder, if Windows had an icon.
    public var icon: String?
    /// How Windows names the app's windows, when its program doesn't tell:
    /// packaged apps such as Settings all run inside the same program.
    public var appID: String? = nil
}

/// Asks Windows for its Start Menu programs and icons. A PowerShell script
/// runs inside the shared session and answers through the shared folder.
public struct AppScan: Sendable {
    public let session: AppSession
    public init(session: AppSession = AppSession()) { self.session = session }

    struct Reply: Decodable {
        var apps: [WindowsApp]?
        var error: String?
    }

    /// Calls `body` with the apps and the folder holding their icons, which is
    /// deleted afterwards.
    public func run<T>(credentials: VM.Credentials, client: String, timeout: TimeInterval = 120,
                       body: ([WindowsApp], URL) throws -> T) throws -> T {
        let fm = FileManager.default
        let name = "scan-\(UUID().uuidString.prefix(8))"
        let folder = session.shareDirectory.appendingPathComponent(name, isDirectory: true)
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: folder) }
        try Self.script.write(to: folder.appendingPathComponent("scan.ps1"), atomically: true, encoding: .utf8)

        // Bypass applies to this one PowerShell process, not to the system.
        let powershell = RDPFile(
            username: credentials.username,
            program: #"C:\Windows\System32\WindowsPowerShell\v1.0\powershell.exe"#, name: "macWinBoat app scan",
            arguments: #"-NoProfile -ExecutionPolicy Bypass -WindowStyle Hidden -File \\tsclient\\#(AppSession.shareName)\\#(name)\scan.ps1"#)
        _ = try session.open(powershell, password: credentials.password, client: client)

        let answer = folder.appendingPathComponent("apps.json")
        let deadline = Date().addingTimeInterval(timeout)
        while !fm.fileExists(atPath: answer.path) {
            guard Date() < deadline else { throw VM.VMError.failed("Windows did not list its apps in time") }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return try body(Self.parse(Data(contentsOf: answer)), folder)
    }

    static func parse(_ data: Data) throws -> [WindowsApp] {
        let reply = try JSONDecoder().decode(Reply.self, from: data)
        guard let apps = reply.apps else { throw VM.VMError.failed("Windows could not list its apps: \(reply.error ?? "unknown error")") }
        return apps
    }

    static let script = #"""
# Lists the Start Menu's programs, with icons, for macWinBoat.
# Writes into the folder it runs from; apps.json appears last, once complete.
$ErrorActionPreference = 'Stop'
$out = $PSScriptRoot
try {
    Add-Type -ReferencedAssemblies System.Drawing -TypeDefinition @'
using System;
using System.Drawing;
using System.Drawing.Imaging;
using System.Runtime.InteropServices;
public static class MWBIcon {
    [StructLayout(LayoutKind.Sequential)] struct Size { public int cx, cy; }
    [ComImport, Guid("bcc18b79-ba16-442f-80c4-8a59c30c463b"), InterfaceType(ComInterfaceType.InterfaceIsIUnknown)]
    interface IShellItemImageFactory { void GetImage(Size size, int flags, out IntPtr bitmap); }
    [DllImport("shell32.dll", CharSet = CharSet.Unicode, PreserveSig = false)]
    static extern void SHCreateItemFromParsingName(string path, IntPtr context, [MarshalAs(UnmanagedType.LPStruct)] Guid id,
                                                   [MarshalAs(UnmanagedType.Interface)] out IShellItemImageFactory item);
    [DllImport("gdi32.dll")]
    static extern bool DeleteObject(IntPtr handle);
    // For packaged apps, whose icon isn't inside a program file.
    public static bool SaveApp(string appId, string png) {
        IShellItemImageFactory item;
        SHCreateItemFromParsingName("shell:AppsFolder\\" + appId, IntPtr.Zero, typeof(IShellItemImageFactory).GUID, out item);
        IntPtr handle;
        item.GetImage(new Size { cx = 256, cy = 256 }, 4 /* icon only */, out handle);
        try {
            using (var opaque = Image.FromHbitmap(handle)) {
                // FromHbitmap keeps the transparency bytes but ignores them.
                var data = opaque.LockBits(new Rectangle(Point.Empty, opaque.Size), ImageLockMode.ReadOnly, PixelFormat.Format32bppRgb);
                try {
                    using (var bitmap = new Bitmap(data.Width, data.Height, data.Stride, PixelFormat.Format32bppPArgb, data.Scan0))
                        bitmap.Save(png, ImageFormat.Png);
                } finally { opaque.UnlockBits(data); }
            }
            return true;
        } finally { DeleteObject(handle); }
    }
    [DllImport("user32.dll", CharSet = CharSet.Unicode)]
    static extern uint PrivateExtractIconsW(string file, int index, int cx, int cy, IntPtr[] icons, uint[] ids, uint count, uint flags);
    [DllImport("user32.dll")]
    static extern bool DestroyIcon(IntPtr icon);
    public static bool Save(string file, int index, string png) {
        var icons = new IntPtr[1];
        uint n = PrivateExtractIconsW(file, index, 256, 256, icons, new uint[1], 1, 0);
        if (n == 0 || n == 0xFFFFFFFF || icons[0] == IntPtr.Zero) return false;
        try {
            using (var icon = Icon.FromHandle(icons[0]))
            using (var bitmap = icon.ToBitmap())
                bitmap.Save(png, ImageFormat.Png);
            return true;
        } finally { DestroyIcon(icons[0]); }
    }
}
'@
    $shell = New-Object -ComObject WScript.Shell
    $found = [ordered]@{}
    function Add-App($name, $program, $arguments, $iconFile, $iconIndex, $appID) {
        $key = "$program|$arguments".ToLowerInvariant()
        if ($found.Contains($key)) { return }
        $icon = "icon-$($found.Count).png"
        $saved = $false
        if ($appID -like '*!*') {
            # The app's own large icon, drawn without a colored tile.
            try {
                $family, $id = $appID -split '!', 2
                $package = Get-AppxPackage | Where-Object PackageFamilyName -eq $family | Select-Object -First 1
                $manifest = [xml](Get-Content -LiteralPath (Join-Path $package.InstallLocation 'AppxManifest.xml') -Raw)
                $entry = @($manifest.Package.Applications.Application) | Where-Object Id -eq $id
                $logo = Join-Path $package.InstallLocation $entry.VisualElements.Square44x44Logo
                Copy-Item -LiteralPath ($logo -replace '\.png$', '.targetsize-256_altform-unplated.png') -Destination (Join-Path $out $icon)
                $saved = $true
            } catch { }
        }
        if ($appID -and -not $saved) { try { $saved = [MWBIcon]::SaveApp($appID, (Join-Path $out $icon)) } catch { } }
        foreach ($try in @(@($iconFile, $iconIndex), @($program, 0))) {
            if ($saved -or -not $try[0]) { continue }
            try { $saved = [MWBIcon]::Save($try[0], $try[1], (Join-Path $out $icon)) } catch { }
        }
        $found[$key] = [ordered]@{
            name = $name; program = $program; arguments = $arguments
            icon = $(if ($saved) { $icon } else { $null }); appID = $appID
        }
    }

    Add-App 'File Explorer' "$env:windir\explorer.exe" '' $null 0
    $skipFolders = '\\(Administrative Tools|Windows Administrative Tools|Accessibility|Startup)\\'
    $roots = [Environment]::GetFolderPath('CommonPrograms'), [Environment]::GetFolderPath('Programs')
    foreach ($link in Get-ChildItem -LiteralPath $roots -Filter *.lnk -Recurse -ErrorAction SilentlyContinue | Sort-Object BaseName) {
        if ($link.FullName -match $skipFolders -or $link.BaseName -match '^uninstall|\buninstall(er)?$') { continue }
        $shortcut = $shell.CreateShortcut($link.FullName)
        $target = [Environment]::ExpandEnvironmentVariables($shortcut.TargetPath)
        if ($target -notmatch '\.exe$' -or -not (Test-Path -LiteralPath $target)) { continue }
        $iconFile, $iconIndex = $null, 0
        if ($shortcut.IconLocation -match '^(.*),(-?\d+)$') {
            $iconFile = [Environment]::ExpandEnvironmentVariables($Matches[1]); $iconIndex = [int]$Matches[2]
        }
        Add-App $link.BaseName $target $shortcut.Arguments $iconFile $iconIndex
    }
    Add-App 'Control Panel' "$env:windir\System32\control.exe" '' $null 0 'Microsoft.Windows.ControlPanel'
    # Packaged apps have no shortcut; their id is "package!app".
    foreach ($app in Get-StartApps | Where-Object { $_.AppID -match '^[^\\{]+![^\\]+$' } | Sort-Object Name) {
        # The Mac has a Settings app of its own.
        $name = $(if ($app.AppID -like 'windows.immersivecontrolpanel_*') { 'Windows Settings' } else { $app.Name })
        Add-App $name "$env:windir\explorer.exe" "shell:AppsFolder\$($app.AppID)" $null 0 $app.AppID
    }
    $result = @{ apps = @($found.Values) }
} catch {
    $result = @{ error = "$_" }
}
$json = ConvertTo-Json $result -Depth 4
[IO.File]::WriteAllText((Join-Path $out 'apps.tmp'), $json, (New-Object Text.UTF8Encoding $false))
Move-Item -LiteralPath (Join-Path $out 'apps.tmp') -Destination (Join-Path $out 'apps.json')
"""#
}
