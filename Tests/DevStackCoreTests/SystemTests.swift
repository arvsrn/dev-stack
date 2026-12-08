import Darwin
import Foundation
import Testing
@testable import DevStackCore

@Suite struct PortsTests {
    @Test func seesAListener() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        _ = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        listen(fd, 16)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &len) } }
        let port = Int(UInt16(bigEndian: addr.sin_port))

        #expect(Ports.isListening(port))
        #expect(!Ports.isFree(port))
        #expect(Ports.pick(preferred: port, taken: []) != port)
    }

    @Test func picksFromTheAutoRangeSkippingTakenPorts() {
        let first = Ports.pick(preferred: nil, taken: [])!
        #expect(Ports.autoRange.contains(first))
        let second = Ports.pick(preferred: nil, taken: [first])!
        #expect(second != first)
    }
}

@Suite struct ProcessTreeTests {
    @Test func walksPastShellsToTheHolder() {
        let me = getpid()
        #expect(ProcessTree.parent(of: me) == getppid())
        #expect(ProcessTree.name(of: me) != nil)
        #expect(ProcessTree.isAlive(me))
        #expect(!ProcessTree.isAlive(999_999))
    }
}

@Suite struct SpawnTests {
    @Test func killingTheGroupKillsGrandchildren() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("out.log")
        // The shell starts a grandchild and prints its pid, then waits.
        let pid = try Spawn.shell(
            "sleep 60 & echo $!; echo hi from $DEV_STACK; wait", in: "/tmp",
            environment: Spawn.baseEnvironment(path: nil), log: log
        )
        var grandchild: Int32?
        for _ in 0..<50 where grandchild == nil {
            usleep(50_000)
            grandchild = (try? String(contentsOf: log, encoding: .utf8))?.split(separator: "\n").first.flatMap { Int32($0) }
        }
        let child = try #require(grandchild)
        #expect(getpgid(child) == pid)
        #expect((try String(contentsOf: log, encoding: .utf8)).contains("hi from 1"))

        Spawn.signalGroup(pid, SIGTERM)
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        for _ in 0..<50 where ProcessTree.isAlive(child) { usleep(20_000) }
        #expect(!ProcessTree.isAlive(child))
        #expect(!Spawn.groupExists(pid))
    }
}
