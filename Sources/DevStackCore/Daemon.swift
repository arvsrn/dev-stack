import Darwin
import Foundation

/// What the daemon remembers between runs.
struct StateFile: Codable {
    var checkouts: [String: Checkout] = [:]
    /// Ports handed out per checkout root and process, so a stack keeps its ports across restarts.
    var ports: [String: [String: Int]] = [:]
    /// Process groups that were running, to clean up if the daemon dies without stopping them.
    var groups: [Int32] = []
    /// Roots of pinned stacks that were running, to start again when the daemon starts.
    var wanted: [String] = []
    /// The PATH each checkout was last brought up with.
    var paths: [String: String] = [:]
}

/// Owns every stack on the machine. Every method must be called on `queue`.
public final class Daemon: StackOwner {
    public let paths: Paths
    public let queue: DispatchQueue
    public private(set) var stacks: [String: StackRuntime] = [:]
    /// Called on `queue` after any stack changes, for the menu bar.
    public var onChange: (() -> Void)?

    var state = StateFile()
    var holderSources: [Int32: DispatchSourceProcess] = [:]
    var timers: [DispatchSourceTimer] = []
    var saveScheduled = false
    var shuttingDown = false
    /// For tests: shorter grace periods.
    public var killGrace: TimeInterval = 10

    public init(paths: Paths, queue: DispatchQueue) {
        self.paths = paths
        self.queue = queue
    }

    // MARK: Lifecycle

    /// Loads state, cleans up after a previous daemon, and starts the pinned stacks that were running.
    public func boot() {
        dispatchPrecondition(condition: .onQueue(queue))
        try? paths.ensure()
        if let data = try? Data(contentsOf: paths.state),
           let saved = try? Wire.decoder.decode(StateFile.self, from: data) {
            state = saved
        }

        let leftovers = state.groups.filter { Spawn.groupExists($0) }
        if !leftovers.isEmpty {
            log("stopping \(leftovers.count) process group(s) left by a previous daemon")
            leftovers.forEach { Spawn.signalGroup($0, SIGTERM) }
            for _ in 0..<30 where leftovers.contains(where: Spawn.groupExists) { usleep(100_000) }
            leftovers.filter(Spawn.groupExists).forEach { Spawn.signalGroup($0, SIGKILL) }
        }
        state.groups = []

        for (root, checkout) in state.checkouts {
            guard FileManager.default.fileExists(atPath: root) else {
                state.checkouts[root] = nil
                state.ports[root] = nil
                state.paths[root] = nil
                continue
            }
            _ = try? runtime(for: checkout)
        }
        let wanted = state.wanted
        state.wanted = []
        for root in wanted {
            guard let stack = stacks[root], stack.config.pinned else { continue }
            log("starting pinned stack \(stack.project)/\(stack.checkout.name)")
            stack.start()
        }
        save()

        every(2) { [weak self] in self?.followGit() }
        every(5) { [weak self] in self?.sweepLeases() }
    }

    /// Stops every stack, then calls `then`. Pinned stacks are remembered and come back on the next boot.
    public func shutdown(then: @escaping () -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        shuttingDown = true
        state.wanted = stacks.values.filter { $0.config.pinned && $0.isActive }.map(\.checkout.root)
        saveNow()
        let active = stacks.values.filter { $0.isActive }
        guard !active.isEmpty else { return then() }
        var remaining = active.count
        for stack in active {
            stack.stop(reason: "Dev Stack quit") {
                remaining -= 1
                if remaining == 0 {
                    self.saveNow()
                    then()
                }
            }
        }
    }

    func every(_ seconds: Double, _ body: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + seconds, repeating: seconds)
        timer.setEventHandler(handler: body)
        timer.resume()
        timers.append(timer)
    }

    // MARK: Requests

    public func handle(_ request: Request, reply: @escaping (Response) -> Void) {
        dispatchPrecondition(condition: .onQueue(queue))
        do {
            switch request.command {
            case .ping:
                reply(.success(message: "dev-stack \(DevStack.version), pid \(getpid())"))
            case .ls:
                reply(.success(list()))
            case .up:
                try up(request, reply: reply)
            case .down:
                try down(request, reply: reply)
            case .restart:
                let stack = try stackFor(directory: request.directory)
                if let path = request.path { setPath(stack, path) }
                restart(stack) { reply(self.result(stack)) }
            case .release:
                let pid = request.holderPid
                if let directory = request.directory {
                    let stack = try stackFor(directory: directory)
                    let removed = stack.removeLeases(pid: pid)
                    reply(.success([stack.info()], message: removed ? "Released." : "You held no lease on it."))
                } else {
                    let count = stacks.values.filter { $0.removeLeases(pid: pid) }.count
                    reply(.success(message: "Released \(count) lease(s)."))
                }
            case .quit:
                reply(.success(message: "Stopping every stack and quitting."))
                shutdown { exit(0) }
            }
        } catch {
            reply(.failure(String(describing: error)))
        }
    }

    func up(_ request: Request, reply: @escaping (Response) -> Void) throws {
        guard let directory = request.directory else { throw ConfigError("up needs a directory") }
        let checkout = try Checkout.find(from: directory)
        let stack = try runtime(for: checkout)
        if let path = request.path { setPath(stack, path) }

        if request.hold == true {
            stack.addLease(Lease(holder: request.holderName ?? "held", pid: nil, since: Date()))
        } else if let pid = request.holderPid, ProcessTree.isAlive(pid) {
            stack.addLease(Lease(holder: request.holderName ?? "pid \(pid)", pid: pid, since: Date()))
            watchHolder(pid)
        }

        if request.wait == false {
            stack.start()
            reply(.success([stack.info()]))
        } else {
            stack.start { reply(self.result(stack)) }
        }
    }

    func down(_ request: Request, reply: @escaping (Response) -> Void) throws {
        let targets: [StackRuntime]
        if request.all == true {
            targets = Array(stacks.values)
        } else if let target = request.target {
            targets = try resolve(target)
        } else {
            targets = [try stackFor(directory: request.directory)]
        }
        let active = targets.filter(\.isActive)
        for stack in targets {
            stack.removeAllLeases()
            state.wanted.removeAll { $0 == stack.checkout.root }
        }
        guard !active.isEmpty else {
            reply(.success(targets.map { $0.info() }, message: "Nothing was running."))
            return
        }
        var remaining = active.count
        for stack in active {
            stack.stop(reason: "stopped with dev-stack down") {
                remaining -= 1
                if remaining == 0 {
                    reply(.success(active.map { $0.info() }, message: "Stopped \(active.count) stack(s)."))
                }
            }
        }
    }

    /// Stops and starts a stack, keeping its leases.
    public func restart(_ stack: StackRuntime, reason: String = "restarting", then: (() -> Void)? = nil) {
        if stack.isActive {
            stack.stop(reason: reason) { stack.start(then: then) }
        } else {
            stack.start(then: then)
        }
    }

    func result(_ stack: StackRuntime) -> Response {
        stack.phase == .failed || stack.phase == .stopped
            ? .failure(stack.message ?? "the stack stopped", stacks: [stack.info()])
            : .success([stack.info()])
    }

    public func list() -> [StackInfo] {
        stacks.values.map { $0.info() }.sorted {
            ($0.project, $0.kind == .main ? 0 : 1, $0.checkout) < ($1.project, $1.kind == .main ? 0 : 1, $1.checkout)
        }
    }

    func stackFor(directory: String?) throws -> StackRuntime {
        guard let directory else { throw ConfigError("no directory given") }
        return try runtime(for: try Checkout.find(from: directory))
    }

    /// `project`, `project/checkout`, or a checkout's path.
    func resolve(_ target: String) throws -> [StackRuntime] {
        if target.hasPrefix("/") || target.hasPrefix(".") {
            return [try stackFor(directory: target)]
        }
        let parts = target.split(separator: "/", maxSplits: 1).map(String.init)
        let matches = stacks.values.filter {
            $0.project == parts[0] && (parts.count == 1 || $0.checkout.name == parts[1])
        }
        guard !matches.isEmpty else {
            let known = Set(stacks.values.map { "\($0.project)/\($0.checkout.name)" }).sorted().joined(separator: ", ")
            throw ConfigError("No stack called \(target). Known: \(known.isEmpty ? "none" : known)")
        }
        return matches
    }

    func runtime(for checkout: Checkout) throws -> StackRuntime {
        if let existing = stacks[checkout.root] { return existing }
        let config = try checkout.loadConfig()
        let project = checkout.projectName(config)
        let stack = StackRuntime(
            checkout: checkout, config: config, queue: queue,
            logDirectory: paths.logDirectory(project: project, checkout: checkout.name), owner: self
        )
        stack.killGrace = killGrace
        stack.path = state.paths[checkout.root]
        stacks[checkout.root] = stack
        state.checkouts[checkout.root] = checkout
        scheduleSave()
        return stack
    }

    func setPath(_ stack: StackRuntime, _ path: String) {
        stack.path = path
        state.paths[stack.checkout.root] = path
        scheduleSave()
    }

    // MARK: Leases

    func watchHolder(_ pid: Int32) {
        guard holderSources[pid] == nil else { return }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: queue)
        source.setEventHandler { [weak self] in
            source.cancel()
            guard let self else { return }
            self.holderSources[pid] = nil
            self.holderGone(pid)
        }
        holderSources[pid] = source
        source.resume()
        // It may have exited before the source was watching.
        if !ProcessTree.isAlive(pid) { holderGone(pid) }
    }

    func holderGone(_ pid: Int32) {
        for stack in stacks.values where stack.removeLeases(pid: pid) {
            log("lease holder \(pid) exited; released \(stack.project)/\(stack.checkout.name)")
        }
    }

    func sweepLeases() {
        for stack in stacks.values {
            for lease in stack.leases {
                if let pid = lease.pid, !ProcessTree.isAlive(pid) { holderGone(pid) }
            }
        }
    }

    // MARK: Git

    func followGit() {
        for stack in stacks.values where stack.config.followGit && (stack.phase == .running || stack.phase == .partial) {
            guard let started = stack.startedHead, let head = stack.checkout.head(), head != started else { continue }
            let short = String(head.prefix(7))
            log("\(stack.project)/\(stack.checkout.name) moved to \(short); restarting")
            restart(stack, reason: "restarting for \(short)")
        }
    }

    // MARK: StackOwner

    public func assignPort(_ stack: StackRuntime, process: String, spec: PortSpec, taken: Set<Int>) throws -> Int? {
        let root = stack.checkout.root
        switch spec {
        case .none:
            return nil
        case .fixed(let port):
            if !Ports.isFree(port) {
                let who = Ports.listener(port).map { " by \($0.command) (pid \($0.pid))" } ?? ""
                throw ConfigError("Port \(port) for \(process) is already in use\(who).")
            }
            return port
        case .auto:
            var excluded = taken
            for (otherRoot, ports) in state.ports where otherRoot != root { excluded.formUnion(ports.values) }
            let preferred = state.ports[root]?[process].flatMap { excluded.contains($0) ? nil : $0 }
            guard let port = Ports.pick(preferred: preferred, taken: excluded) else {
                throw ConfigError("No free port left in \(Ports.autoRange) for \(process).")
            }
            state.ports[root, default: [:]][process] = port
            scheduleSave()
            return port
        }
    }

    public func stackChanged(_ stack: StackRuntime) {
        if !shuttingDown {
            let root = stack.checkout.root
            state.wanted.removeAll { $0 == root }
            if stack.config.pinned && stack.isActive { state.wanted.append(root) }
        }
        scheduleSave()
        onChange?()
    }

    // MARK: Persistence

    func scheduleSave() {
        guard !saveScheduled else { return }
        saveScheduled = true
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.saveNow() }
    }

    func save() { saveNow() }

    func saveNow() {
        saveScheduled = false
        state.groups = stacks.values.flatMap(\.processGroups)
        guard let data = try? Wire.encoder.encode(state) else { return }
        try? data.write(to: paths.state, options: .atomic)
    }

    public func log(_ message: String) {
        let line = "\(ISO8601DateFormatter().string(from: Date())) \(message)\n"
        FileHandle.standardError.write(Data(line.utf8))
    }
}
