import Darwin
import Foundation

/// Listens on a Unix socket for one JSON request per connection and writes one JSON response back.
public final class SocketServer {
    let path: String
    let handlerQueue: DispatchQueue
    let handler: (Request, @escaping (Response) -> Void) -> Void
    var fd: Int32 = -1
    var source: DispatchSourceRead?

    public init(path: String, queue: DispatchQueue, handler: @escaping (Request, @escaping (Response) -> Void) -> Void) {
        self.path = path
        self.handlerQueue = queue
        self.handler = handler
    }

    public func start() throws {
        unlink(path)
        fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SpawnError(description: "socket: \(String(cString: strerror(errno)))") }
        var addr = try unixAddress(path)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard bound == 0, listen(fd, 64) == 0 else {
            throw SpawnError(description: "could not listen on \(path): \(String(cString: strerror(errno)))")
        }
        chmod(path, 0o600)
        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: .global())
        source.setEventHandler { [weak self] in self?.accept() }
        self.source = source
        source.resume()
    }

    public func stop() {
        source?.cancel()
        if fd >= 0 { close(fd) }
        unlink(path)
    }

    func accept() {
        let client = Darwin.accept(fd, nil, nil)
        guard client >= 0 else { return }
        DispatchQueue.global().async { [self] in
            guard let line = readLine(client),
                  let request = try? Wire.decoder.decode(Request.self, from: line)
            else {
                write(client, .failure("could not read the request"))
                return
            }
            handlerQueue.async {
                self.handler(request) { response in
                    DispatchQueue.global().async { write(client, response) }
                }
            }
        }
    }
}

/// Sends requests to the daemon.
public enum Client {
    public static func send(_ request: Request, paths: Paths) throws -> Response {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SpawnError(description: "socket failed") }
        defer { close(fd) }
        var addr = try unixAddress(paths.socket.path)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size)) }
        }
        guard connected == 0 else { throw NotRunning() }
        var data = try Wire.encoder.encode(request)
        data.append(0x0A)
        guard writeAll(fd, data) else { throw SpawnError(description: "could not send to the daemon") }
        guard let line = readLine(fd) else { throw SpawnError(description: "the daemon closed the connection") }
        return try Wire.decoder.decode(Response.self, from: line)
    }

    public struct NotRunning: Error {}

    public static func isRunning(paths: Paths) -> Bool {
        (try? send(Request(command: .ping), paths: paths))?.ok == true
    }

    /// Starts `executable daemon` in its own session if no daemon answers, and waits for it.
    public static func ensureDaemon(paths: Paths, executable: String, arguments: [String] = ["daemon"]) throws {
        if isRunning(paths: paths) { return }
        try paths.ensure()
        _ = try Spawn.spawn(
            executable, [executable] + arguments, in: paths.home.path,
            environment: ProcessInfo.processInfo.environment, log: paths.daemonLog, newSession: true
        )
        for _ in 0..<100 {
            if isRunning(paths: paths) { return }
            usleep(50_000)
        }
        throw SpawnError(description: "the daemon did not start; see \(paths.daemonLog.path)")
    }
}

func unixAddress(_ path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    let bytes = Array(path.utf8)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < capacity else { throw SpawnError(description: "socket path is too long: \(path)") }
    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    return addr
}

func readLine(_ fd: Int32) -> Data? {
    var data = Data()
    var buffer = [UInt8](repeating: 0, count: 65536)
    while data.count < 16_000_000 {
        let n = read(fd, &buffer, buffer.count)
        if n <= 0 { break }
        data.append(contentsOf: buffer[0..<n])
        if let newline = data.firstIndex(of: 0x0A) { return data[..<newline] }
    }
    return data.isEmpty ? nil : data
}

@discardableResult
func writeAll(_ fd: Int32, _ data: Data) -> Bool {
    data.withUnsafeBytes { raw in
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, raw.baseAddress! + offset, raw.count - offset)
            if n <= 0 { return false }
            offset += n
        }
        return true
    }
}

func write(_ fd: Int32, _ response: Response) {
    if var data = try? Wire.encoder.encode(response) {
        data.append(0x0A)
        writeAll(fd, data)
    }
    close(fd)
}
