import Darwin
import Foundation

public enum Ports {
    /// The range automatic ports are drawn from, away from the usual 3000/4000/5173/8080 defaults.
    public static let autoRange = 42000...42999

    /// True when something accepts TCP connections on the port, over IPv4 or IPv6 loopback.
    public static func isListening(_ port: Int) -> Bool {
        connects(port, family: AF_INET) || connects(port, family: AF_INET6)
    }

    /// True when nothing listens on the port and it can be bound on every interface.
    public static func isFree(_ port: Int) -> Bool {
        !isListening(port) && canBind(port, family: AF_INET) && canBind(port, family: AF_INET6)
    }

    /// The first free port in the auto range that is not in `taken`, preferring `preferred` if it is free.
    public static func pick(preferred: Int?, taken: Set<Int>, range: ClosedRange<Int> = autoRange) -> Int? {
        if let preferred, isFree(preferred) { return preferred }
        return range.first { !taken.contains($0) && isFree($0) }
    }

    /// The pid listening on a port, for error messages. Uses lsof, so it is slow; call it only when explaining.
    public static func listener(_ port: Int) -> (pid: Int32, command: String)? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        process.arguments = ["-nP", "-iTCP:\(port)", "-sTCP:LISTEN", "-Fpc"]
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        guard (try? process.run()) != nil else { return nil }
        let text = String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        var pid: Int32?
        var command = ""
        for line in text.split(separator: "\n") {
            if line.hasPrefix("p"), pid == nil { pid = Int32(line.dropFirst()) }
            if line.hasPrefix("c"), command.isEmpty { command = String(line.dropFirst()) }
        }
        return pid.map { ($0, command) }
    }

    private static func connects(_ port: Int, family: Int32) -> Bool {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        if family == AF_INET {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        } else {
            var addr = sockaddr_in6()
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            addr.sin6_addr = in6addr_loopback
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
        }
    }

    private static func canBind(_ port: Int, family: Int32) -> Bool {
        let fd = socket(family, SOCK_STREAM, 0)
        guard fd >= 0 else { return family == AF_INET6 } // no IPv6 on this machine: nothing to clash with
        defer { close(fd) }
        // Servers set SO_REUSEADDR, so a port whose old connections are in TIME_WAIT is free to them too.
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        if family == AF_INET {
            var addr = sockaddr_in()
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = in_port_t(UInt16(port).bigEndian)
            addr.sin_addr.s_addr = INADDR_ANY
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) == 0
                }
            }
        } else {
            var addr = sockaddr_in6()
            addr.sin6_family = sa_family_t(AF_INET6)
            addr.sin6_port = in_port_t(UInt16(port).bigEndian)
            addr.sin6_addr = in6addr_any
            return withUnsafePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) == 0
                }
            }
        }
    }
}
