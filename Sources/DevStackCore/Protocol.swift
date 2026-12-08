import Foundation

/// A request sent to the daemon over its socket, one JSON object per line.
public struct Request: Codable, Sendable {
    public enum Command: String, Codable, Sendable {
        case up, down, restart, release, ls, ping, quit
    }

    public var command: Command
    /// The directory the command was run from; the daemon works out its checkout.
    public var directory: String?
    /// For `down`: a checkout root, `project`, `project/checkout`, or nil with `all`.
    public var target: String?
    public var all: Bool?
    /// For `up`: who holds the lease. Absent with `hold` for a lease that lasts until `down`.
    public var holderPid: Int32?
    public var holderName: String?
    public var hold: Bool?
    /// For `up`: return only once the stack is running (or has failed).
    public var wait: Bool?
    /// The caller's PATH, so processes find the same tools the caller would.
    public var path: String?

    public init(command: Command) { self.command = command }
}

public struct Response: Codable, Sendable {
    public var ok: Bool
    public var error: String?
    public var message: String?
    public var stacks: [StackInfo]?

    public static func success(_ stacks: [StackInfo] = [], message: String? = nil) -> Response {
        Response(ok: true, error: nil, message: message, stacks: stacks)
    }

    public static func failure(_ error: String, stacks: [StackInfo]? = nil) -> Response {
        Response(ok: false, error: error, message: nil, stacks: stacks)
    }
}

public struct StackInfo: Codable, Sendable, Equatable {
    public var project: String
    public var checkout: String
    public var kind: CheckoutKind
    public var root: String
    public var host: String
    public var state: String
    public var message: String?
    public var pinned: Bool
    public var followGit: Bool
    /// When an unleased stack will stop, if it is counting down.
    public var stopsAt: Date?
    public var processes: [ProcessStatus]
    public var leases: [LeaseInfo]

    public var isActive: Bool { ["starting", "running", "partial", "stopping"].contains(state) }
    /// The first process with a URL, which is what "Open" opens.
    public var primaryURL: String? { processes.first { $0.url != nil }?.url }
}

public struct ProcessStatus: Codable, Sendable, Equatable {
    public var name: String
    public var state: String
    public var pid: Int32?
    public var port: Int?
    public var url: String?
    public var exitStatus: Int32?
    public var log: String
}

public struct LeaseInfo: Codable, Sendable, Equatable {
    public var holder: String
    public var pid: Int32?
    public var since: Date
}

enum Wire {
    static let encoder: JSONEncoder = {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        return e
    }()

    static let decoder: JSONDecoder = {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }()
}
