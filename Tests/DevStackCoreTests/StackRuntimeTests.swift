import Darwin
import Foundation
import Testing
@testable import DevStackCore

/// Hands out ports from the auto range and records changes.
final class TestOwner: StackOwner {
    var changes = 0
    func assignPort(_ stack: StackRuntime, process: String, spec: PortSpec, taken: Set<Int>) throws -> Int? {
        switch spec {
        case .none: return nil
        case .fixed(let port): return port
        case .auto: return Ports.pick(preferred: nil, taken: taken, range: 43000...43999)
        }
    }
    func stackChanged(_ stack: StackRuntime) { changes += 1 }
}

/// A stack in a temporary folder, driven on a private queue.
final class Harness {
    let dir: URL
    let queue = DispatchQueue(label: "test.stack")
    let owner = TestOwner()
    let stack: StackRuntime

    init(_ toml: String, kind: CheckoutKind = .worktree) throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("ds-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        try toml.write(to: dir.appendingPathComponent("dev-stack.toml"), atomically: true, encoding: .utf8)
        let checkout = Checkout(root: dir.path, mainRoot: dir.path, kind: kind, name: kind == .main ? "main" : "test")
        let config = try checkout.loadConfig()
        stack = StackRuntime(
            checkout: checkout, config: config, queue: queue,
            logDirectory: dir.appendingPathComponent("logs"), owner: owner
        )
        stack.killGrace = 2
        stack.restartDelay = 0.05
    }

    deinit {
        queue.sync { stack.stop() }
        _ = wait(timeout: 5) { $0.phase == .stopped || $0.phase == .failed }
        try? FileManager.default.removeItem(at: dir)
    }

    func on<T>(_ body: (StackRuntime) -> T) -> T { queue.sync { body(stack) } }

    /// Polls until `condition` holds, returning whether it did.
    @discardableResult
    func wait(timeout: TimeInterval = 15, _ condition: (StackRuntime) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if queue.sync(execute: { condition(stack) }) { return true }
            usleep(50_000)
        }
        return false
    }

    func process(_ name: String) -> ProcessStatus? { on { $0.info().processes.first { $0.name == name } } }
}

let httpServer = "exec /usr/bin/python3 -m http.server --bind 127.0.0.1 ${port}"

@Suite(.serialized) struct StackRuntimeTests {
    @Test func startsInOrderAndStopsEverything() throws {
        let h = try Harness("""
        [process.worker]
        run = "echo api=$API_URL port=$DEV_STACK_SERVER_PORT; exec sleep 60"
        needs = ["server"]
        env = { API_URL = "${server.url}" }

        [process.server]
        run = "\(httpServer)"
        port = "auto"
        """)
        var settled = false
        h.on { $0.start { settled = true } }
        #expect(h.wait { $0.phase == .running })
        #expect(h.on { _ in settled })

        let server = try #require(h.process("server"))
        let port = try #require(server.port)
        #expect(Ports.isListening(port))
        #expect(server.url == "http://test.\(h.dir.lastPathComponent.lowercased()).localhost:\(port)"
            || server.url?.hasSuffix(".localhost:\(port)") == true)

        let worker = try #require(h.process("worker"))
        let workerPid = try #require(worker.pid)
        h.wait { _ in (try? String(contentsOfFile: worker.log, encoding: .utf8))?.contains("port=\(port)") == true }
        let log = try String(contentsOfFile: worker.log, encoding: .utf8)
        #expect(log.contains("api=http://"))
        #expect(log.contains("port=\(port)"))

        h.on { $0.stop() }
        #expect(h.wait { $0.phase == .stopped })
        #expect(!Ports.isListening(port))
        #expect(!ProcessTree.isAlive(workerPid))
    }

    @Test func stopStackWhenAProcessExits() throws {
        let h = try Harness("""
        [process.server]
        run = "\(httpServer)"
        port = "auto"

        [process.app]
        run = "sleep 0.5"
        needs = ["server"]
        on_exit = "stop-stack"
        """)
        h.on { $0.start() }
        #expect(h.wait { $0.phase == .running })
        let port = try #require(h.process("server")?.port)
        #expect(h.wait { $0.phase == .stopped })
        #expect(h.on { $0.message } == "app exited, so the stack stopped")
        #expect(!Ports.isListening(port))
    }

    @Test func nothingLeavesTheRestRunning() throws {
        let h = try Harness("""
        [process.server]
        run = "\(httpServer)"
        port = "auto"

        [process.app]
        run = "sleep 0.5"
        needs = ["server"]
        """)
        h.on { $0.start() }
        #expect(h.wait { $0.phase == .running })
        #expect(h.wait { $0.phase == .partial })
        #expect(h.process("app")?.state == "exited")
        #expect(h.process("server")?.state == "running")

        // Bringing it up again starts only what exited.
        let serverPid = h.process("server")?.pid
        h.on { $0.start() }
        #expect(h.wait { $0.phase == .partial && $0.info().processes.first { $0.name == "app" }?.pid == nil })
        #expect(h.process("server")?.pid == serverPid)
    }

    @Test func restartsACrashButGivesUpOnALoop() throws {
        let h = try Harness("""
        [process.flaky]
        run = "sleep 0.1; exit 3"
        on_exit = "nothing"
        on_crash = "restart"

        [process.steady]
        run = "exec sleep 60"
        """)
        h.on { $0.start() }
        #expect(h.wait { $0.message?.contains("keeps exiting") == true })
        #expect(h.process("flaky")?.state == "crashed")
        #expect(h.process("flaky")?.exitStatus == 3)
        #expect(h.on { $0.phase } == .partial)
    }

    @Test func failsWhenAPortNeverOpens() throws {
        let h = try Harness("""
        [process.server]
        run = "exec sleep 60"
        port = "auto"
        ready = 1
        """)
        h.on { $0.start() }
        #expect(h.wait { $0.phase == .failed })
        #expect(h.on { $0.message }?.contains("did not open port") == true)
    }

    @Test func failsWhenANeededProcessDiesFirst() throws {
        let h = try Harness("""
        [process.server]
        run = "exit 1"
        port = "auto"

        [process.client]
        run = "exec sleep 60"
        needs = ["server"]
        """)
        h.on { $0.start() }
        #expect(h.wait { $0.phase == .failed })
        #expect(h.on { $0.message }?.contains("server exited before it was ready") == true)
    }

    @Test func failsWhenSetupFails() throws {
        let h = try Harness("""
        setup = "exit 7"
        [process.server]
        run = "exec sleep 60"
        """)
        h.on { $0.start() }
        #expect(h.wait { $0.phase == .failed })
        #expect(h.on { $0.message }?.contains("setup command failed (exit 7)") == true)
    }

    @Test func stopsWhenTheLastLeaseGoes() throws {
        let h = try Harness("""
        idle = "1s"
        [process.server]
        run = "exec sleep 60"
        """)
        h.on {
            $0.addLease(Lease(holder: "agent", pid: 4242, since: Date()))
            $0.start()
        }
        #expect(h.wait { $0.phase == .running })
        usleep(1_500_000)
        #expect(h.on { $0.phase } == .running)

        h.on { $0.removeLeases(pid: 4242) }
        #expect(h.on { $0.stopsAt } != nil)
        #expect(h.wait(timeout: 5) { $0.phase == .stopped })
        #expect(h.on { $0.message }?.contains("no one using it") == true)
    }

    @Test func pinnedStacksIgnoreLeases() throws {
        let h = try Harness("""
        idle = "1s"
        [main]
        pinned = true
        [process.server]
        run = "exec sleep 60"
        """, kind: .main)
        h.on { $0.start() }
        #expect(h.wait { $0.phase == .running })
        #expect(h.on { $0.stopsAt } == nil)
        usleep(1_500_000)
        #expect(h.on { $0.phase } == .running)
    }
}

@Suite(.serialized) struct StackRestartTests {
    /// The leader (a shell that does not exec) exits on SIGTERM before its server child does, as pnpm does.
    @Test func waitsForTheWholeGroupSoPortsStayTheSame() throws {
        let h = try Harness("""
        [process.server]
        run = "trap 'exit 0' TERM; /usr/bin/python3 -c 'import signal,time,http.server as h; signal.signal(signal.SIGTERM, lambda *a: (time.sleep(1), exit(0))); h.HTTPServer((\\"127.0.0.1\\", ${port}), h.SimpleHTTPRequestHandler).serve_forever()' & wait"
        port = "auto"
        """)
        h.on { $0.start() }
        #expect(h.wait { $0.phase == .running })
        let port = try #require(h.process("server")?.port)

        var stopped = false
        h.on { $0.stop { stopped = true } }
        #expect(h.wait { _ in stopped })
        // By the time the stack reports stopped, the child has let go of the port.
        #expect(!Ports.isListening(port))
        #expect(Ports.isFree(port))
    }
}
