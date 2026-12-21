import Foundation

/// Lends Windows' unused memory back to the Mac when the Mac runs short.
///
/// QEMU gives Windows `Balloon.maximumMiB`; the virtio balloon driver inside
/// Windows can then be asked to hand memory back, down to `minimumMiB`. Only
/// Intel Macs use it for now.
public enum Balloon {
    public static let maximumMiB = 6656   // 6.5 GB
    // Windows 11 needs 4 GB; less crashed it while starting.
    public static let minimumMiB = 4096

    public static func isUsed(on platform: Platform = .host) -> Bool { platform == .intel }

    /// How much Windows should have for the Mac's memory pressure.
    public static func target(for pressure: DispatchSource.MemoryPressureEvent) -> Int {
        if pressure.contains(.critical) { return minimumMiB }
        if pressure.contains(.warning) { return (minimumMiB + maximumMiB) / 2 }
        return maximumMiB
    }

    /// Asks Windows to use `mib` of memory. Does nothing if Windows isn't running.
    public static func set(_ mib: Int, vm: VM = VM()) {
        guard isUsed(), vm.isRunning else { return }
        _ = try? vm.qmp().execute("balloon", arguments: ["value": mib * 1_048_576])
    }

    /// Watches the Mac's memory pressure and resizes Windows to match.
    /// Keep the returned source alive.
    public static func follow() -> DispatchSourceMemoryPressure? {
        guard isUsed() else { return nil }
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .global())
        source.setEventHandler { set(target(for: source.data)) }
        source.resume()
        return source
    }
}
