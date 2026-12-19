import Foundation

/// The Swift side of DockBridge, the library that runs inside FreeRDP and
/// connects Windows apps to their Dock icons.
public enum DockBridge {
    /// From FreeRDP: `pid`, and `apps` with the number of windows per program.
    public static let state = Notification.Name("com.macwinboat.dock.state")
    public static let query = Notification.Name("com.macwinboat.dock.query")
    /// To FreeRDP, with `program`.
    public static let raise = Notification.Name("com.macwinboat.dock.raise")
    public static let close = Notification.Name("com.macwinboat.dock.close")

    static let libraryName = "libDockBridge.dylib"

    /// How a program is named in notifications.
    public static func key(forProgram program: String, appID: String?) -> String { (appID ?? program).lowercased() }

    /// Dock apps for programs that aren't in the Start Menu.
    public static var extraAppsDirectory: URL { Paths.appSupport.appendingPathComponent("dock", isDirectory: true) }

    /// The library next to this executable (a build) or inside its app bundle.
    static func library(forExecutable path: String) -> URL? {
        let folder = URL(fileURLWithPath: path).resolvingSymlinksInPath().deletingLastPathComponent()
        return [folder.appendingPathComponent(libraryName),
                folder.deletingLastPathComponent().appendingPathComponent("Frameworks/\(libraryName)")]
            .first { FileManager.default.fileExists(atPath: $0.path) }
    }

    public static var library: URL? { Bundle.main.executablePath.flatMap(library(forExecutable:)) }

    /// Makes a Dock app for a program without a launcher and returns it.
    public static func makeApp(program: String, icon: URL?, tool: String) throws -> URL {
        let file = program.split(separator: "\\").last.map(String.init) ?? program
        var name = (file as NSString).deletingPathExtension
        var info = [Launchers.programKey: program]
        if !program.contains("\\"), let bang = program.firstIndex(of: "!") {
            // A packaged app, "publisher.name_hash!app", is opened by its id.
            name = program[..<bang].split(separator: "_").first?.split(separator: ".").last.map(String.init) ?? program
            info = [Launchers.programKey: #"C:\Windows\explorer.exe"#, Launchers.argumentsKey: #"shell:AppsFolder\"# + program,
                    Launchers.appIDKey: program]
        }
        let app = AppBundle(name: name.prefix(1).uppercased() + name.dropFirst(), directory: extraAppsDirectory,
                            extraInfo: info,
                            identifier: AppBundle(name: "dock " + program).identifier)
        try app.write(executable: tool, icon: icon.flatMap(Launchers.icns(fromPNG:)))
        return app.url
    }
}
