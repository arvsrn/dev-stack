import Darwin
import Foundation
import Testing
@testable import DevStackCore

/// A daemon serving a socket in a temporary home, and a git repository to run stacks from.
final class DaemonHarness {
    let home: URL
    let repo: String
    let paths: Paths
    let queue = DispatchQueue(label: "test.daemon")
    let daemon: Daemon
    let server: SocketServer

    init(_ toml: String) throws {
        // Unix socket paths are limited to 104 bytes, so stay short.
        home = URL(fileURLWithPath: "/tmp/ds-" + UUID().uuidString.prefix(8))
        paths = Paths(home: home)
        repo = home.appendingPathComponent("Demo App").path
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        try toml.write(toFile: repo + "/dev-stack.toml", atomically: true, encoding: .utf8)
        Self.git(["init", "-q", "-b", "main"], in: repo)
        Self.commit("first", in: repo)

        daemon = Daemon(paths: paths, queue: queue)
        daemon.killGrace = 2
        server = SocketServer(path: paths.socket.path, queue: queue) { [daemon] request, reply in
            daemon.handle(request, reply: reply)
        }
        queue.sync { daemon.boot() }
        try server.start()
    }

    deinit {
        let done = DispatchSemaphore(value: 0)
        queue.async { self.daemon.shutdown { done.signal() } }
        _ = done.wait(timeout: .now() + 10)
        server.stop()
        try? FileManager.default.removeItem(at: home)
    }

    static func git(_ args: [String], in dir: String) {
        _ = DevStackCore.git(["-c", "user.name=t", "-c", "user.email=t@t"] + args, in: dir)
    }

    static func commit(_ message: String, in dir: String) {
        git(["add", "-A"], in: dir)
        git(["commit", "-q", "--allow-empty", "-m", message], in: dir)
    }

    func send(_ command: Request.Command, _ configure: (inout Request) -> Void = { _ in }) throws -> Response {
        var request = Request(command: command)
        configure(&request)
        return try Client.send(request, paths: paths)
    }

    func stack(_ name: String = "main") -> StackInfo? {
        (try? send(.ls))?.stacks?.first { $0.checkout == name }
    }

    @discardableResult
    func wait(timeout: TimeInterval = 90, _ condition: () -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if condition() { return true }
            usleep(100_000)
        }
        return false
    }
}

/// A process that stands in for an agent: it holds a lease until it is killed.
func fakeAgent() throws -> pid_t {
    try Spawn.spawn("/bin/sleep", ["sleep", "120"], in: "/tmp", environment: [:], log: URL(fileURLWithPath: "/dev/null"))
}

@Suite(.serialized) struct DaemonTests {
    let toml = """
    idle = "1s"

    [process.web]
    run = "exec /usr/bin/python3 -m http.server --bind 127.0.0.1 ${port}"
    port = "auto"

    [main]
    follow_git = true
    """

    @Test func upWaitsForTheStackAndTheLeaseKeepsItUp() throws {
        let h = try DaemonHarness(toml)
        let agent = try fakeAgent()

        let response = try h.send(.up) {
            $0.directory = h.repo
            $0.holderPid = agent
            $0.holderName = "agent"
        }
        #expect(response.ok, "\(response.error ?? "")")
        let info = try #require(response.stacks?.first)
        #expect(info.project == "demo-app")
        #expect(info.host == "demo-app.localhost")
        #expect(info.state == "running")
        #expect(info.leases.map(\.holder) == ["agent"])
        let port = try #require(info.processes.first?.port)
        #expect(Ports.isListening(port))

        // A second up from the same holder reuses the stack.
        let again = try h.send(.up) { $0.directory = h.repo; $0.holderPid = agent }
        #expect(again.stacks?.first?.processes.first?.pid == info.processes.first?.pid)
        #expect(again.stacks?.first?.leases.count == 1)

        // The agent goes away; after the idle time the stack stops.
        kill(agent, SIGKILL)
        var status: Int32 = 0
        waitpid(agent, &status, 0)
        #expect(h.wait { h.stack()?.state == "stopped" })
        #expect(!Ports.isListening(port))
    }

    @Test func downStopsByProjectName() throws {
        let h = try DaemonHarness(toml)
        let up = try h.send(.up) { $0.directory = h.repo; $0.hold = true; $0.holderName = "me" }
        #expect(up.ok)
        let down = try h.send(.down) { $0.target = "demo-app" }
        #expect(down.ok)
        #expect(down.message == "Stopped 1 stack(s).")
        #expect(h.stack()?.state == "stopped")
        #expect(h.stack()?.leases.isEmpty == true)

        let unknown = try h.send(.down) { $0.target = "nope" }
        #expect(!unknown.ok)
        #expect(unknown.error?.contains("Known: demo-app/main") == true)
    }

    @Test func keepsPortsAcrossRestarts() throws {
        let h = try DaemonHarness(toml)
        let first = try h.send(.up) { $0.directory = h.repo; $0.hold = true }
        let restarted = try h.send(.restart) { $0.directory = h.repo }
        #expect(restarted.ok)
        #expect(first.stacks?.first?.processes.first?.port == restarted.stacks?.first?.processes.first?.port)
        #expect(first.stacks?.first?.processes.first?.pid != restarted.stacks?.first?.processes.first?.pid)
    }

    @Test func restartsWhenHeadMoves() throws {
        let h = try DaemonHarness(toml)
        let up = try h.send(.up) { $0.directory = h.repo; $0.hold = true }
        let pid = try #require(up.stacks?.first?.processes.first?.pid)

        DaemonHarness.commit("second", in: h.repo)
        #expect(h.wait {
            let info = h.stack()
            return info?.state == "running" && info?.processes.first?.pid != pid
        })
        #expect(h.stack()?.message == nil || h.stack()?.message?.contains("restarting") == true)
    }

    @Test func worktreesGetTheirOwnStack() throws {
        let h = try DaemonHarness(toml)
        let worktree = h.home.appendingPathComponent("wt").path
        DaemonHarness.git(["worktree", "add", "-q", "-b", "feature/Login", worktree], in: h.repo)

        let main = try h.send(.up) { $0.directory = h.repo; $0.hold = true }
        let wt = try h.send(.up) { $0.directory = worktree; $0.hold = true }
        #expect(main.ok && wt.ok)
        let wtInfo = try #require(wt.stacks?.first)
        #expect(wtInfo.checkout == "login")
        #expect(wtInfo.host == "login.demo-app.localhost")
        #expect(wtInfo.processes.first?.port != main.stacks?.first?.processes.first?.port)

        let list = try h.send(.ls)
        #expect(list.stacks?.map(\.checkout) == ["main", "login"])
    }

    @Test func explainsAMissingConfig() throws {
        let h = try DaemonHarness(toml)
        let other = h.home.appendingPathComponent("plain").path
        try FileManager.default.createDirectory(atPath: other, withIntermediateDirectories: true)
        DaemonHarness.git(["init", "-q"], in: other)
        let response = try h.send(.up) { $0.directory = other }
        #expect(!response.ok)
        #expect(response.error?.contains("dev-stack init") == true)
    }

    @Test func aNewDaemonCleansUpAfterADeadOne() throws {
        let h = try DaemonHarness(toml)
        let up = try h.send(.up) { $0.directory = h.repo; $0.hold = true }
        let pid = try #require(up.stacks?.first?.processes.first?.pid)
        h.queue.sync { h.daemon.saveNow() }

        // A second daemon booting from the same state stops what the first left running.
        let second = Daemon(paths: h.paths, queue: DispatchQueue(label: "second"))
        second.queue.sync { second.boot() }
        #expect(!ProcessTree.isAlive(pid) || h.wait(timeout: 5) { !ProcessTree.isAlive(pid) })
    }
}
