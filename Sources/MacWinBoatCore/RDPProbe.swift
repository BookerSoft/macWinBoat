import Foundation

/// Tells whether Windows itself is answering on the forwarded RDP port.
/// QEMU accepts connections there even while Windows is still booting, so
/// this sends an RDP connection request and waits for a reply.
public enum RDPProbe {
    /// TPKT header and X.224 connection request, asking for TLS or NLA.
    static let request: [UInt8] = [3, 0, 0, 19, 14, 0xE0, 0, 0, 0, 0, 0, 1, 0, 8, 0, 3, 0, 0, 0]

    public static func isReady(port: Int, timeout: Int = 3) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var tv = timeval(tv_sec: timeout, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(UInt16(port).bigEndian)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard connected == 0, write(fd, request, request.count) == request.count else { return false }
        var reply: UInt8 = 0
        return read(fd, &reply, 1) == 1 && reply == 3 // a TPKT packet
    }

    public static func waitUntilReady(port: Int, timeout: TimeInterval = 180) throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !isReady(port: port) {
            guard Date() < deadline else { throw VM.VMError.failed("Windows did not finish starting within \(Int(timeout)) seconds") }
            Thread.sleep(forTimeInterval: 1)
        }
    }
}
