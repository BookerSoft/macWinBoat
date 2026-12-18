import Foundation

/// One program from the Windows Start Menu.
public struct WindowsApp: Codable, Sendable, Equatable {
    public var name: String
    public var program: String
    public var arguments: String
    /// PNG file name in the shared folder, if Windows had an icon.
    public var icon: String?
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
    function Add-App($name, $program, $arguments, $iconFile, $iconIndex) {
        $key = "$program|$arguments".ToLowerInvariant()
        if ($found.Contains($key)) { return }
        $icon = "icon-$($found.Count).png"
        $saved = $false
        foreach ($try in @(@($iconFile, $iconIndex), @($program, 0))) {
            if ($saved -or -not $try[0]) { continue }
            try { $saved = [MWBIcon]::Save($try[0], $try[1], (Join-Path $out $icon)) } catch { }
        }
        $found[$key] = [ordered]@{
            name = $name; program = $program; arguments = $arguments
            icon = $(if ($saved) { $icon } else { $null })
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
    $result = @{ apps = @($found.Values) }
} catch {
    $result = @{ error = "$_" }
}
$json = ConvertTo-Json $result -Depth 4
[IO.File]::WriteAllText((Join-Path $out 'apps.tmp'), $json, (New-Object Text.UTF8Encoding $false))
Move-Item -LiteralPath (Join-Path $out 'apps.tmp') -Destination (Join-Path $out 'apps.json')
"""#
}
