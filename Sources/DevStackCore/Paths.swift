import Foundation

/// Where Dev Stack keeps its socket, state and logs. `DEV_STACK_HOME` overrides the default, for tests.
public struct Paths: Sendable {
    public let home: URL

    public init(home: URL? = nil) {
        if let home {
            self.home = home
        } else if let env = ProcessInfo.processInfo.environment["DEV_STACK_HOME"], !env.isEmpty {
            self.home = URL(fileURLWithPath: env)
        } else {
            self.home = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".local/state/dev-stack")
        }
    }

    public var socket: URL { home.appendingPathComponent("daemon.sock") }
    public var lock: URL { home.appendingPathComponent("daemon.lock") }
    public var daemonLog: URL { home.appendingPathComponent("daemon.log") }
    public var state: URL { home.appendingPathComponent("state.json") }
    public var logs: URL { home.appendingPathComponent("logs") }

    public func logDirectory(project: String, checkout: String) -> URL {
        logs.appendingPathComponent(project).appendingPathComponent(checkout)
    }

    public func ensure() throws {
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: logs, withIntermediateDirectories: true)
    }
}
