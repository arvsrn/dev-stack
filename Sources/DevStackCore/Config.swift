import Foundation

public enum ExitAction: String, Codable, Sendable, CaseIterable {
    case nothing
    case stopStack = "stop-stack"
    case restart
}

public enum PortSpec: Equatable, Sendable {
    case none
    case auto
    case fixed(Int)
}

public struct ProcessSpec: Equatable, Sendable {
    public var name: String
    public var run: String
    public var cwd: String?
    public var port: PortSpec
    /// Environment in the order it was written; values may contain `${...}` references.
    public var env: [(key: String, value: String)]
    public var needs: [String]
    public var onExit: ExitAction
    public var onCrash: ExitAction
    /// Seconds to wait for the port to accept connections.
    public var ready: Int

    public static func == (a: ProcessSpec, b: ProcessSpec) -> Bool {
        a.name == b.name && a.run == b.run && a.cwd == b.cwd && a.port == b.port
            && a.env.map(\.key) == b.env.map(\.key) && a.env.map(\.value) == b.env.map(\.value)
            && a.needs == b.needs && a.onExit == b.onExit && a.onCrash == b.onCrash && a.ready == b.ready
    }
}

public enum CheckoutKind: String, Codable, Sendable {
    case main
    case worktree
}

/// A project's `dev-stack.toml`, resolved for one kind of checkout.
public struct StackConfig: Equatable, Sendable {
    public var name: String?
    public var processes: [ProcessSpec]
    public var pinned: Bool
    /// Seconds an unleased stack waits before stopping; nil means never.
    public var idle: Int?
    public var followGit: Bool
    public var setup: String?
    /// Host name for URLs, which may refer to ${checkout} and ${project}. Nil means the default .localhost name.
    public var host: String?

    public static let fileName = "dev-stack.toml"
    public static let localFileName = "dev-stack.local.toml"
    public static let defaultIdle = 30
    public static let defaultReady = 120

    public func process(_ name: String) -> ProcessSpec? { processes.first { $0.name == name } }
}

public struct ConfigError: Error, CustomStringConvertible, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var description: String { message }
}

extension StackConfig {
    /// Loads `dev-stack.toml` from `root`, lays `dev-stack.local.toml` over it, then the section for `kind`.
    /// The local file is looked for in `root` first, then in `fallbackLocalDirectory` (the main checkout),
    /// so personal preferences apply to every worktree.
    public static func load(root: URL, kind: CheckoutKind, fallbackLocalDirectory: URL? = nil) throws -> StackConfig {
        let file = root.appendingPathComponent(fileName)
        guard let text = try? String(contentsOf: file, encoding: .utf8) else {
            throw ConfigError("No \(fileName) in \(root.path). Run `dev-stack init` to write one.")
        }
        var table = try parseFile(text, name: fileName)
        for dir in [root, fallbackLocalDirectory].compactMap({ $0 }) {
            let local = dir.appendingPathComponent(localFileName)
            if let localText = try? String(contentsOf: local, encoding: .utf8) {
                table = table.merged(with: try parseFile(localText, name: local.path))
                break
            }
        }
        return try resolve(table, kind: kind)
    }

    private static func parseFile(_ text: String, name: String) throws -> TOMLTable {
        do { return try TOML.parse(text) } catch let error as TOMLError {
            throw ConfigError("\(name), \(error)")
        }
    }

    static let rootKeys: Set<String> = ["name", "process", "main", "worktree", "pinned", "idle", "follow_git", "setup", "host"]
    static let sectionKeys: Set<String> = ["process", "pinned", "idle", "follow_git", "setup", "host"]
    static let processKeys: Set<String> = ["run", "cwd", "port", "env", "needs", "on_exit", "on_crash", "ready"]

    public static func resolve(_ table: TOMLTable, kind: CheckoutKind) throws -> StackConfig {
        try checkKeys(table, allowed: rootKeys, where: "the top level")
        var effective = table
        if let section = table[kind.rawValue] {
            guard let sectionTable = section.table else { throw ConfigError("[\(kind.rawValue)] must be a table") }
            try checkKeys(sectionTable, allowed: sectionKeys, where: "[\(kind.rawValue)]")
            effective = effective.merged(with: sectionTable)
        }

        let name = try string(effective["name"], "name")
        guard let processTable = effective["process"]?.table, !processTable.isEmpty else {
            throw ConfigError("Define at least one process, for example [process.web] with run = \"npm run dev\".")
        }

        var processes: [ProcessSpec] = []
        for processName in processTable.keys {
            guard let spec = processTable[processName]!.table else {
                throw ConfigError("process.\(processName) must be a table")
            }
            processes.append(try process(processName, spec))
        }
        try checkNeeds(processes)

        return StackConfig(
            name: name.map(slug),
            processes: processes,
            pinned: try bool(effective["pinned"], "pinned") ?? false,
            idle: try idleSeconds(effective["idle"]),
            followGit: try bool(effective["follow_git"], "follow_git") ?? false,
            setup: try string(effective["setup"], "setup"),
            host: try string(effective["host"], "host")
        )
    }

    private static func process(_ name: String, _ t: TOMLTable) throws -> ProcessSpec {
        let label = "process.\(name)"
        try checkKeys(t, allowed: processKeys, where: "[\(label)]")
        guard !name.isEmpty, name.allSatisfy({ $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" }) else {
            throw ConfigError("Process names may use letters, digits, - and _: \"\(name)\"")
        }
        guard let run = try string(t["run"], "\(label).run"), !run.isEmpty else {
            throw ConfigError("\(label) needs a run command")
        }

        let port: PortSpec
        switch t["port"] {
        case nil: port = .none
        case .string("auto"): port = .auto
        case .integer(let n) where (1...65535).contains(n): port = .fixed(n)
        default: throw ConfigError("\(label).port must be \"auto\" or a port number")
        }

        var env: [(key: String, value: String)] = []
        if let value = t["env"] {
            guard let envTable = value.table else { throw ConfigError("\(label).env must be a table") }
            for key in envTable.keys {
                switch envTable[key]! {
                case .string(let s): env.append((key, s))
                case .integer(let i): env.append((key, String(i)))
                case .boolean(let b): env.append((key, String(b)))
                default: throw ConfigError("\(label).env.\(key) must be a string")
                }
            }
        }

        var needs: [String] = []
        if let value = t["needs"] {
            guard let list = value.array, list.allSatisfy({ $0.string != nil }) else {
                throw ConfigError("\(label).needs must be a list of process names")
            }
            needs = list.compactMap(\.string)
        }

        let onExit = try action(t["on_exit"], "\(label).on_exit") ?? .nothing
        let onCrash = try action(t["on_crash"], "\(label).on_crash") ?? onExit

        var ready = defaultReady
        if let value = t["ready"] {
            guard let n = value.integer, n > 0 else { throw ConfigError("\(label).ready must be a number of seconds") }
            ready = n
        }

        return ProcessSpec(
            name: name, run: run, cwd: try string(t["cwd"], "\(label).cwd"), port: port, env: env,
            needs: needs, onExit: onExit, onCrash: onCrash, ready: ready
        )
    }

    private static func checkNeeds(_ processes: [ProcessSpec]) throws {
        let names = Set(processes.map(\.name))
        for p in processes {
            for need in p.needs where !names.contains(need) {
                throw ConfigError("process.\(p.name) needs \"\(need)\", which is not a process")
            }
        }
        _ = try startOrder(processes)
    }

    /// Processes ordered so that each comes after everything it needs, keeping written order otherwise.
    public static func startOrder(_ processes: [ProcessSpec]) throws -> [ProcessSpec] {
        var done: [String] = []
        var visiting: Set<String> = []
        let byName = Dictionary(uniqueKeysWithValues: processes.map { ($0.name, $0) })
        func visit(_ p: ProcessSpec, chain: [String]) throws {
            if done.contains(p.name) { return }
            if visiting.contains(p.name) {
                throw ConfigError("processes need each other in a loop: \((chain + [p.name]).joined(separator: " → "))")
            }
            visiting.insert(p.name)
            for need in p.needs { try visit(byName[need]!, chain: chain + [p.name]) }
            visiting.remove(p.name)
            done.append(p.name)
        }
        for p in processes { try visit(p, chain: []) }
        return done.map { byName[$0]! }
    }

    private static func checkKeys(_ t: TOMLTable, allowed: Set<String>, where place: String) throws {
        for key in t.keys where !allowed.contains(key) {
            throw ConfigError("Unknown key \"\(key)\" in \(place). Known keys: \(allowed.sorted().joined(separator: ", ")).")
        }
    }

    private static func string(_ v: TOMLValue?, _ key: String) throws -> String? {
        guard let v else { return nil }
        guard let s = v.string else { throw ConfigError("\(key) must be a string, not \(v.typeName)") }
        return s
    }

    private static func bool(_ v: TOMLValue?, _ key: String) throws -> Bool? {
        guard let v else { return nil }
        guard let b = v.boolean else { throw ConfigError("\(key) must be true or false") }
        return b
    }

    private static func action(_ v: TOMLValue?, _ key: String) throws -> ExitAction? {
        guard let v else { return nil }
        guard let s = v.string, let a = ExitAction(rawValue: s) else {
            throw ConfigError("\(key) must be one of: \(ExitAction.allCases.map(\.rawValue).joined(separator: ", "))")
        }
        return a
    }

    private static func idleSeconds(_ v: TOMLValue?) throws -> Int? {
        guard let v else { return defaultIdle }
        if case .integer(let n) = v, n >= 0 { return n }
        if let s = v.string {
            if s == "never" { return nil }
            if let n = Duration.seconds(s) { return n }
        }
        throw ConfigError("idle must be a duration like \"30s\" or \"5m\", or \"never\"")
    }
}

public enum Duration {
    /// Parses "45", "30s", "5m" or "2h" into seconds.
    public static func seconds(_ s: String) -> Int? {
        let trimmed = s.trimmingCharacters(in: .whitespaces)
        guard let unit = trimmed.last else { return nil }
        let multipliers: [Character: Int] = ["s": 1, "m": 60, "h": 3600]
        if let m = multipliers[unit], let n = Int(trimmed.dropLast()), n >= 0 { return n * m }
        if let n = Int(trimmed), n >= 0 { return n }
        return nil
    }
}

/// Lowercase letters, digits and single hyphens: safe in host names and paths.
public func slug(_ s: String) -> String {
    var out = ""
    var lastHyphen = true
    for c in s.lowercased() {
        if (c >= "a" && c <= "z") || (c >= "0" && c <= "9") {
            out.append(c)
            lastHyphen = false
        } else if !lastHyphen {
            out.append("-")
            lastHyphen = true
        }
    }
    while out.hasSuffix("-") { out.removeLast() }
    return String(out.prefix(40)).trimmingCharacters(in: CharacterSet(charactersIn: "-"))
}
