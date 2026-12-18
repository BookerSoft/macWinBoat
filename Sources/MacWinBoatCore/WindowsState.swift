import Foundation

/// What the menu bar shows about Windows.
public enum WindowsState: Sendable, Equatable {
    /// The VM's files can't be seen, usually because its drive isn't connected.
    case unavailable
    case off
    case starting
    case running
    case shuttingDown

    public var title: String {
        switch self {
        case .unavailable: "Windows drive not connected"
        case .off: "Windows is off"
        case .starting: "Windows is starting…"
        case .running: "Windows is running"
        case .shuttingDown: "Windows is shutting down…"
        }
    }
}

/// Works out the state from what can be observed from outside the VM. A booting
/// Windows and one that is shutting down look the same (QEMU runs, RDP doesn't
/// answer), so this remembers whether RDP has answered since the VM started.
public struct WindowsStateTracker: Sendable {
    public private(set) var state: WindowsState = .off
    private var wasReady = false
    private var stopRequested = false

    public init() {}

    public mutating func requestedStop() {
        stopRequested = true
        if state == .running || state == .starting { state = .shuttingDown }
    }

    /// `rdpReady` is only asked for when the answer matters.
    public mutating func update(vmExists: Bool, vmRunning: Bool, rdpReady: () -> Bool) {
        guard vmRunning else {
            (wasReady, stopRequested) = (false, false)
            state = vmExists ? .off : .unavailable
            return
        }
        // Windows keeps answering for a while after it is asked to shut down.
        if stopRequested { state = .shuttingDown; return }
        if rdpReady() {
            wasReady = true
            state = .running
        } else {
            state = wasReady ? .shuttingDown : .starting
        }
    }

    /// Windows didn't act on the request, so go back to showing what it does.
    public mutating func stopTimedOut() { stopRequested = false }
}
