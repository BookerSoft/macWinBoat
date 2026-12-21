import Foundation

/// Minimal client for QEMU's JSON control protocol (QMP) over a Unix socket.
public final class QMPClient {
    public enum QMPError: Error, CustomStringConvertible {
        case connect(String), io(String), qemu(String)
        public var description: String {
            switch self {
            case .connect(let s): "cannot connect to QMP: \(s)"
            case .io(let s): "QMP I/O error: \(s)"
            case .qemu(let s): "QEMU error: \(s)"
            }
        }
    }

    private let fd: Int32
    private var buffer = Data()

    public init(socketPath: String) throws {
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw QMPError.connect(String(cString: strerror(errno))) }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path) - 1
        guard socketPath.utf8.count <= maxLen else {
            close(fd); throw QMPError.connect("socket path too long: \(socketPath)")
        }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.copyBytes(from: socketPath.utf8)
            raw[socketPath.utf8.count] = 0
        }
        let ok = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Foundation.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else {
            let msg = String(cString: strerror(errno)); close(fd); throw QMPError.connect(msg)
        }
        var tv = timeval(tv_sec: 10, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        _ = try readMessage() // greeting
        _ = try execute("qmp_capabilities")
    }

    deinit { close(fd) }

    /// Runs a command and returns its "return" value.
    @discardableResult
    public func execute(_ command: String, arguments: [String: Any]? = nil) throws -> Any? {
        var msg: [String: Any] = ["execute": command]
        if let arguments { msg["arguments"] = arguments }
        var data = try JSONSerialization.data(withJSONObject: msg)
        data.append(0x0A)
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        guard written == data.count else { throw QMPError.io("short write") }
        while true {
            let reply = try readMessage()
            if reply["event"] != nil { continue } // async events are not replies
            if let err = reply["error"] as? [String: Any] {
                throw QMPError.qemu(err["desc"] as? String ?? "\(err)")
            }
            return reply["return"]
        }
    }

    /// Presses and releases one key, by QEMU key name (e.g. "ret", "spc").
    public func sendKey(_ key: String) throws {
        try execute("send-key", arguments: ["keys": [["type": "qcode", "data": key]]])
    }

    /// Types text as on a US keyboard, holding Shift where needed.
    public func type(_ text: String) throws {
        let plain: [Character: String] = [
            "-": "minus", "=": "equal", "[": "bracket_left", "]": "bracket_right", "\\": "backslash",
            ";": "semicolon", "'": "apostrophe", "`": "grave_accent", ",": "comma", ".": "dot",
            "/": "slash", " ": "spc"]
        let shifted: [Character: String] = [
            "!": "1", "@": "2", "#": "3", "$": "4", "%": "5", "^": "6", "&": "7", "*": "8", "(": "9", ")": "0",
            "_": "minus", "+": "equal", "{": "bracket_left", "}": "bracket_right", "|": "backslash",
            ":": "semicolon", "\"": "apostrophe", "~": "grave_accent", "<": "comma", ">": "dot", "?": "slash"]
        for c in text {
            let key: String, shift: Bool
            if c.isASCII, c.isLetter || c.isNumber { (key, shift) = (String(c).lowercased(), c.isUppercase) }
            else if let k = plain[c] { (key, shift) = (k, false) }
            else if let k = shifted[c] { (key, shift) = (k, true) }
            else { throw QMPError.qemu("can't type a character in the password") }
            var keys: [[String: String]] = [["type": "qcode", "data": key]]
            if shift { keys.insert(["type": "qcode", "data": "shift"], at: 0) }
            try execute("send-key", arguments: ["keys": keys])
            Thread.sleep(forTimeInterval: 0.05)
        }
    }

    public func screenshot(to path: String) throws {
        try execute("screendump", arguments: ["filename": path, "format": "png"])
    }

    private func readMessage() throws -> [String: Any] {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                if line.isEmpty { continue }
                guard let obj = try JSONSerialization.jsonObject(with: line) as? [String: Any] else {
                    throw QMPError.io("unexpected reply")
                }
                return obj
            }
            var chunk = [UInt8](repeating: 0, count: 4096)
            let n = read(fd, &chunk, chunk.count)
            guard n > 0 else { throw QMPError.io(n == 0 ? "connection closed" : String(cString: strerror(errno))) }
            buffer.append(contentsOf: chunk[0..<n])
        }
    }
}
