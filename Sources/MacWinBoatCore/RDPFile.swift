import Foundation

/// Builds a `.rdp` file that opens a single Windows program as a RemoteApp,
/// so it appears as its own window on the Mac instead of a full desktop.
public struct RDPFile: Sendable, Equatable {
    public var host: String
    public var port: Int
    public var username: String
    /// Full path inside Windows, for example `C:\Windows\System32\notepad.exe`.
    public var program: String
    /// Shown as the window's name.
    public var name: String
    public var arguments: String?

    public init(
        host: String = "127.0.0.1",
        port: Int = 13389,
        username: String,
        program: String,
        name: String,
        arguments: String? = nil
    ) {
        self.host = host
        self.port = port
        self.username = username
        self.program = program
        self.name = name
        self.arguments = arguments
    }

    public var contents: String {
        var lines = [
            "full address:s:\(host):\(port)",
            "username:s:\(username)",
            "remoteapplicationmode:i:1",
            "remoteapplicationprogram:s:\(program)",
            "remoteapplicationname:s:\(name)",
            "disableremoteappcapscheck:i:1",
            "prompt for credentials on client:i:0",
            "authentication level:i:0",
            "redirectclipboard:i:1",
            "audiomode:i:0",
        ]
        if let arguments {
            lines.append("remoteapplicationcmdline:s:\(arguments)")
        }
        return lines.joined(separator: "\r\n") + "\r\n"
    }

    /// Arguments for FreeRDP 3 (`xfreerdp` / `sdl-freerdp`) to open the same app.
    /// The password is deliberately left out; FreeRDP prompts for it, or the
    /// caller passes it through `/from-stdin`.
    public var freeRDPArguments: [String] { freeRDPArguments(sharedSession: false) }

    /// With `sharedSession`, FreeRDP also accepts more apps through a FIFO.
    public func freeRDPArguments(sharedSession: Bool) -> [String] {
        var appSpec = "program:\(program),name:\(name)"
        if let arguments { appSpec += ",cmd:\(arguments)" }
        if sharedSession { appSpec += ",command-pipe" }
        return [
            "/v:\(host):\(port)",
            "/u:\(username)",
            "/app:\(appSpec)",
            "/cert:ignore",
            "+clipboard",
            "/sound:sys:mac",
        ]
    }
}
