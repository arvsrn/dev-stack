import Darwin
import Foundation

/// What a stack asks of whoever owns it: ports that stay the same across restarts, and word of every change.
public protocol StackOwner: AnyObject {
    func assignPort(_ stack: StackRuntime, process: String, spec: PortSpec, taken: Set<Int>) throws -> Int?
    func stackChanged(_ stack: StackRuntime)
}

public struct Lease: Sendable {
    public var holder: String
    public var pid: Int32?
    public var since: Date
}

/// The running state of one checkout's stack. Every method must be called on `queue`.
public final class StackRuntime {
    public enum Phase: String {
        case stopped, starting, running, partial, stopping, failed
    }

    enum ProcessPhase: Equatable {
        case waiting
        case starting
        case ready
        case exited(status: Int32, crashed: Bool)
        case stopped
    }

    final class Proc {
        var spec: ProcessSpec
        var phase: ProcessPhase = .stopped
        var pid: pid_t?
        var port: Int?
        var startedAt = Date.distantPast
        var restarts: [Date] = []
        var stopRequested = false
        var exitSource: DispatchSourceProcess?
        let log: URL

        init(spec: ProcessSpec, log: URL) {
            self.spec = spec
            self.log = log
        }

        var isRunning: Bool { pid != nil }
    }

    public let checkout: Checkout
    public private(set) var config: StackConfig
    public private(set) var project: String
    public private(set) var host: String
    public private(set) var phase: Phase = .stopped
    public private(set) var message: String?
    public private(set) var leases: [Lease] = []
    public private(set) var stopsAt: Date?
    /// The commit the stack was started at, for follow_git.
    public private(set) var startedHead: String?
    /// The PATH processes run with, from whoever last brought the stack up.
    public var path: String?

    let queue: DispatchQueue
    let logDirectory: URL
    weak var owner: StackOwner?
    var procs: [Proc] = []
    var generation = 0
    var setupPid: pid_t?
    var setupSource: DispatchSourceProcess?
    var readyTimer: DispatchSourceTimer?
    var idleWork: DispatchWorkItem?
    var settledWaiters: [() -> Void] = []
    var stoppedWaiters: [() -> Void] = []
    var failing: String?

    /// How long stopping waits after SIGTERM before SIGKILL.
    public var killGrace: TimeInterval = 10
    /// How long a process with on_exit/on_crash = "restart" waits before starting again.
    public var restartDelay: TimeInterval = 1
    public static let restartLimit = 5

    public init(checkout: Checkout, config: StackConfig, queue: DispatchQueue, logDirectory: URL, owner: StackOwner?) {
        self.checkout = checkout
        self.config = config
        self.project = checkout.projectName(config)
        self.host = (try? checkout.host(project: project, config: config)) ?? checkout.host(project: project)
        self.queue = queue
        self.logDirectory = logDirectory
        self.owner = owner
        self.procs = config.processes.map { Proc(spec: $0, log: logDirectory.appendingPathComponent("\($0.name).log")) }
    }

    public var isActive: Bool { [.starting, .running, .partial, .stopping].contains(phase) }

    /// Process group ids still running, so a restarted daemon can clean up after this one.
    public var processGroups: [Int32] { procs.compactMap(\.pid) + (setupPid.map { [$0] } ?? []) }

    // MARK: Starting

    /// Starts the stack, or the processes of a partly running one that have exited.
    /// `then` runs once the stack is running, has failed, or has stopped.
    public func start(then: (() -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        switch phase {
        case .running:
            then?()
            return
        case .starting:
            if let then { settledWaiters.append(then) }
            return
        case .stopping:
            stoppedWaiters.append { [weak self] in self?.start(then: then) }
            return
        case .partial:
            if let then { settledWaiters.append(then) }
            phase = .starting
            message = nil
            for p in procs where !p.isRunning { p.phase = .waiting }
            changed()
            pump()
            return
        case .stopped, .failed:
            break
        }

        if let then { settledWaiters.append(then) }
        do {
            try reloadConfig()
        } catch {
            fail(String(describing: error))
            return
        }

        generation += 1
        phase = .starting
        message = nil
        failing = nil
        startedHead = checkout.head()
        var taken = Set<Int>()
        do {
            for p in procs {
                p.port = try owner?.assignPort(self, process: p.spec.name, spec: p.spec.port, taken: taken)
                if let port = p.port { taken.insert(port) }
                p.phase = .waiting
                p.restarts = []
            }
        } catch {
            fail(String(describing: error))
            return
        }
        changed()

        if let setup = config.setup {
            runSetup(setup)
        } else {
            pump()
        }
    }

    func reloadConfig() throws {
        let fresh = try checkout.loadConfig()
        guard fresh != config else { return }
        config = fresh
        project = checkout.projectName(fresh)
        host = try checkout.host(project: project, config: fresh)
        procs = fresh.processes.map { Proc(spec: $0, log: logDirectory.appendingPathComponent("\($0.name).log")) }
    }

    func runSetup(_ command: String) {
        let log = logDirectory.appendingPathComponent("setup.log")
        writeHeader(log, "setup: \(command)")
        do {
            let pid = try Spawn.shell(command, in: checkout.root, environment: environment(for: nil), log: log)
            setupPid = pid
            let generation = self.generation
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            source.setEventHandler { [weak self] in
                guard let self else { return }
                source.cancel()
                var status: Int32 = 0
                waitpid(pid, &status, 0)
                self.setupPid = nil
                self.setupSource = nil
                guard generation == self.generation, self.phase == .starting else { return }
                if status == 0 {
                    self.pump()
                } else {
                    self.fail("setup command failed (\(describeStatus(status))); see \(log.path)")
                }
            }
            setupSource = source
            source.resume()
        } catch {
            fail(String(describing: error))
        }
    }

    /// Starts every waiting process whose needs are ready, and settles the stack once all are.
    func pump() {
        guard phase == .starting || phase == .partial else { return }
        let ready = Set(procs.filter { $0.phase == .ready }.map(\.spec.name))
        for p in procs where p.phase == .waiting && p.spec.needs.allSatisfy(ready.contains) {
            launch(p)
            if phase != .starting && phase != .partial { return }
        }
        if procs.contains(where: { $0.phase == .starting }) { ensureReadyTimer() } else { stopReadyTimer() }
        if procs.allSatisfy({ $0.phase == .ready }) {
            phase = .running
            settle()
        }
        changed()
    }

    func launch(_ p: Proc) {
        let ports = Dictionary(uniqueKeysWithValues: procs.compactMap { q in q.port.map { (q.spec.name, $0) } })
        let vars = Interpolation.variables(project: project, checkout: checkout, host: host, ports: ports, process: p.spec.name)
        let command: String
        var env = environment(for: p)
        do {
            command = try Interpolation.expand(p.spec.run, vars, in: "process.\(p.spec.name).run")
            for (key, value) in p.spec.env {
                env[key] = try Interpolation.expand(value, vars, in: "process.\(p.spec.name).env.\(key)")
            }
        } catch {
            fail(String(describing: error))
            return
        }

        let directory = p.spec.cwd.map { URL(fileURLWithPath: $0, relativeTo: URL(fileURLWithPath: checkout.root, isDirectory: true)).standardizedFileURL.path } ?? checkout.root
        rotate(p.log)
        writeHeader(p.log, command)
        do {
            let pid = try Spawn.shell(command, in: directory, environment: env, log: p.log)
            p.pid = pid
            p.stopRequested = false
            p.startedAt = Date()
            p.phase = p.port == nil ? .ready : .starting
            let generation = self.generation
            let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
            source.setEventHandler { [weak self, weak p] in
                source.cancel()
                guard let self, let p else { return }
                self.exited(p, pid: pid, generation: generation)
            }
            p.exitSource = source
            source.resume()
        } catch {
            fail(String(describing: error))
        }
    }

    func environment(for p: Proc?) -> [String: String] {
        var env = Spawn.baseEnvironment(path: path)
        env["DEV_STACK_PROJECT"] = project
        env["DEV_STACK_CHECKOUT"] = checkout.name
        env["DEV_STACK_HOST"] = host
        for q in procs {
            guard let port = q.port else { continue }
            env[Interpolation.envName(q.spec.name, "PORT")] = String(port)
            env[Interpolation.envName(q.spec.name, "URL")] = "http://\(host):\(port)"
        }
        if let port = p?.port { env["PORT"] = String(port) }
        return env
    }

    func ensureReadyTimer() {
        guard readyTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 0.2, repeating: 0.25)
        timer.setEventHandler { [weak self] in self?.checkReadiness() }
        readyTimer = timer
        timer.resume()
    }

    func stopReadyTimer() {
        readyTimer?.cancel()
        readyTimer = nil
    }

    func checkReadiness() {
        var progressed = false
        for p in procs where p.phase == .starting {
            guard let port = p.port else { continue }
            if Ports.isListening(port) {
                p.phase = .ready
                progressed = true
            } else if Date().timeIntervalSince(p.startedAt) > TimeInterval(p.spec.ready) {
                fail("\(p.spec.name) did not open port \(port) within \(p.spec.ready)s; see \(p.log.path)")
                return
            }
        }
        if progressed { pump() }
    }

    // MARK: Exits

    func exited(_ p: Proc, pid: pid_t, generation: Int) {
        var status: Int32 = 0
        waitpid(pid, &status, 0)
        p.exitSource = nil
        // Whatever the leader started goes with it. Until the whole group is gone the process still
        // counts as running: a child left behind may hold the port the next start needs.
        reapGroup(pid) { [weak self] in
            p.pid = nil
            self?.leaderExited(p, status: status, generation: generation)
        }
    }

    /// Calls `then` once no process is left in the group, sending SIGTERM and later SIGKILL to stragglers.
    func reapGroup(_ group: pid_t, then: @escaping () -> Void) {
        guard Spawn.groupExists(group) else { return then() }
        Spawn.signalGroup(group, SIGTERM)
        let killAt = Date().addingTimeInterval(killGrace)
        func poll() {
            guard Spawn.groupExists(group) else { return then() }
            if Date() > killAt { Spawn.signalGroup(group, SIGKILL) }
            if Date() > killAt.addingTimeInterval(5) { return then() } // unkillable; give up waiting
            queue.asyncAfter(deadline: .now() + 0.1, execute: poll)
        }
        queue.asyncAfter(deadline: .now() + 0.1, execute: poll)
    }

    func leaderExited(_ p: Proc, status: Int32, generation: Int) {

        if p.stopRequested || generation != self.generation {
            p.phase = .stopped
            checkStopped()
            changed()
            return
        }

        let crashed = !(didExit(status) && exitCode(status) == 0)
        let wasReady = p.phase == .ready
        p.phase = .exited(status: status, crashed: crashed)
        let action = crashed ? p.spec.onCrash : p.spec.onExit
        let what = "\(p.spec.name) \(crashed ? "crashed (\(describeStatus(status)))" : "exited")"

        switch action {
        case .restart:
            let now = Date()
            p.restarts = p.restarts.filter { now.timeIntervalSince($0) < 60 } + [now]
            if p.restarts.count > Self.restartLimit {
                message = "\(what) and keeps exiting, so it was left stopped; see \(p.log.path)"
                settleAfterExit(p, wasReady: wasReady)
            } else {
                message = "\(what); restarting it"
                p.phase = .waiting
                if phase == .running { phase = .starting }
                queue.asyncAfter(deadline: .now() + restartDelay) { [weak self] in
                    guard let self, generation == self.generation, p.phase == .waiting else { return }
                    self.pump()
                }
            }
        case .stopStack:
            stop(reason: "\(what), so the stack stopped")
            return
        case .nothing:
            message = what
            settleAfterExit(p, wasReady: wasReady)
        }
        changed()
    }

    func settleAfterExit(_ p: Proc, wasReady: Bool) {
        if !wasReady && phase == .starting {
            let blocked = procs.contains { $0.phase == .waiting && needsTransitively($0, p.spec.name) }
            if blocked || procs.allSatisfy({ !$0.isRunning }) {
                fail("\(p.spec.name) exited before it was ready; see \(p.log.path)")
                return
            }
        }
        if procs.allSatisfy({ !$0.isRunning && $0.phase != .waiting }) {
            phase = .stopped
            stopReadyTimer()
            settle()
        } else if phase == .running {
            phase = .partial
        } else if phase == .starting, procs.allSatisfy({ $0.phase == .ready || !$0.isRunning }),
                  !procs.contains(where: { $0.phase == .waiting })
        {
            phase = .partial
            settle()
        }
        evaluateIdle()
    }

    func needsTransitively(_ p: Proc, _ name: String) -> Bool {
        var seen: Set<String> = []
        var stack = p.spec.needs
        while let next = stack.popLast() {
            if next == name { return true }
            guard seen.insert(next).inserted, let q = procs.first(where: { $0.spec.name == next }) else { continue }
            stack += q.spec.needs
        }
        return false
    }

    // MARK: Stopping

    /// Stops every process. `reason` is shown afterwards; `then` runs once everything has exited.
    public func stop(reason: String? = nil, then: (() -> Void)? = nil) {
        dispatchPrecondition(condition: .onQueue(queue))
        if let then { stoppedWaiters.append(then) }
        if let reason { message = reason }
        cancelIdle()
        stopReadyTimer()
        guard phase != .stopped || procs.contains(where: \.isRunning) else {
            checkStopped()
            return
        }
        phase = .stopping
        for p in procs {
            if p.phase == .waiting { p.phase = .stopped }
            guard let pid = p.pid else { continue }
            p.stopRequested = true
            Spawn.signalGroup(pid, SIGTERM)
        }
        if let pid = setupPid {
            setupSource?.cancel()
            setupSource = nil
            Spawn.signalGroup(pid, SIGTERM)
            DispatchQueue.global().async { var s: Int32 = 0; waitpid(pid, &s, 0) }
            setupPid = nil
        }
        let generation = self.generation
        queue.asyncAfter(deadline: .now() + killGrace) { [weak self] in
            guard let self, generation == self.generation, self.phase == .stopping else { return }
            for p in self.procs { if let pid = p.pid { Spawn.signalGroup(pid, SIGKILL) } }
        }
        changed()
        checkStopped()
    }

    func checkStopped() {
        guard !procs.contains(where: \.isRunning), setupPid == nil else { return }
        guard phase == .stopping || phase == .stopped || phase == .failed else { return }
        if let failing {
            phase = .failed
            message = failing
            self.failing = nil
        } else {
            phase = .stopped
        }
        for p in procs where p.phase != .stopped {
            if case .exited = p.phase { continue }
            p.phase = .stopped
        }
        settle()
        let waiters = stoppedWaiters
        stoppedWaiters = []
        waiters.forEach { $0() }
        changed()
    }

    func fail(_ reason: String) {
        failing = reason
        message = reason
        if procs.contains(where: \.isRunning) || setupPid != nil {
            stop(reason: reason)
        } else {
            phase = .stopping
            checkStopped()
        }
    }

    func settle() {
        let waiters = settledWaiters
        settledWaiters = []
        waiters.forEach { $0() }
        evaluateIdle()
    }

    // MARK: Leases

    /// Adds a lease, replacing one from the same holder.
    public func addLease(_ lease: Lease) {
        if let pid = lease.pid {
            leases.removeAll { $0.pid == pid }
        } else {
            leases.removeAll { $0.pid == nil && $0.holder == lease.holder }
        }
        leases.append(lease)
        evaluateIdle()
        changed()
    }

    /// Removes the leases of a holder. Returns whether any were removed.
    @discardableResult
    public func removeLeases(pid: Int32?) -> Bool {
        let before = leases.count
        leases.removeAll { $0.pid == pid }
        guard leases.count != before else { return false }
        evaluateIdle()
        changed()
        return true
    }

    public func removeAllLeases() {
        leases = []
        evaluateIdle()
        changed()
    }

    /// Counts down to stopping when an active, unpinned stack has no leases.
    func evaluateIdle() {
        let shouldCount = [.starting, .running, .partial].contains(phase) && !config.pinned && leases.isEmpty
        if shouldCount, let idle = config.idle {
            guard idleWork == nil else { return }
            let work = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.idleWork = nil
                self.stopsAt = nil
                self.stop(reason: "stopped after \(idle)s with no one using it")
            }
            idleWork = work
            stopsAt = Date().addingTimeInterval(TimeInterval(idle))
            queue.asyncAfter(deadline: .now() + .seconds(idle), execute: work)
        } else {
            cancelIdle()
        }
    }

    func cancelIdle() {
        idleWork?.cancel()
        idleWork = nil
        stopsAt = nil
    }

    // MARK: Reporting

    func changed() { owner?.stackChanged(self) }

    public func info() -> StackInfo {
        StackInfo(
            project: project, checkout: checkout.name, kind: checkout.kind, root: checkout.root, host: host,
            state: phase.rawValue, message: message, pinned: config.pinned, followGit: config.followGit,
            stopsAt: stopsAt,
            processes: procs.map { p in
                var exitStatus: Int32?
                let state: String
                switch p.phase {
                case .waiting: state = "waiting"
                case .starting: state = "starting"
                case .ready: state = "running"
                case .stopped: state = "stopped"
                case .exited(let status, let crashed):
                    state = crashed ? "crashed" : "exited"
                    exitStatus = didExit(status) ? exitCode(status) : -signalNumber(status)
                }
                return ProcessStatus(
                    name: p.spec.name, state: state, pid: p.pid, port: p.port,
                    url: p.port.map { "http://\(host):\($0)" }, exitStatus: exitStatus, log: p.log.path
                )
            },
            leases: leases.map { LeaseInfo(holder: $0.holder, pid: $0.pid, since: $0.since) }
        )
    }

    // MARK: Logs

    func writeHeader(_ log: URL, _ line: String) {
        let stamp = ISO8601DateFormatter().string(from: Date())
        let text = "\n── dev-stack \(stamp) ── \(line)\n"
        if let handle = try? FileHandle(forWritingTo: log) {
            handle.seekToEndOfFile()
            handle.write(Data(text.utf8))
            try? handle.close()
        } else {
            try? FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? Data(text.utf8).write(to: log)
        }
    }

    /// Keeps one previous log once a log passes 10 MB.
    func rotate(_ log: URL) {
        guard let size = (try? FileManager.default.attributesOfItem(atPath: log.path))?[.size] as? Int,
              size > 10_000_000 else { return }
        let old = log.appendingPathExtension("1")
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: log, to: old)
    }
}

func didExit(_ status: Int32) -> Bool { status & 0x7f == 0 }
func exitCode(_ status: Int32) -> Int32 { (status >> 8) & 0xff }
func signalNumber(_ status: Int32) -> Int32 { status & 0x7f }

func describeStatus(_ status: Int32) -> String {
    if didExit(status) { return "exit \(exitCode(status))" }
    let sig = signalNumber(status)
    return "signal \(sig)\(sig == SIGKILL ? ", killed" : sig == SIGSEGV ? ", segfault" : "")"
}
