import Darwin
import Foundation

public struct SpawnError: Error, CustomStringConvertible {
    public let description: String
}

/// Starts shell commands in their own process group, with output appended to a log file.
public enum Spawn {
    /// Runs `command` with `/bin/sh -c` in `directory`. The child leads a new process group whose id is its pid,
    /// so the whole tree it starts can be signalled at once.
    public static func shell(
        _ command: String, in directory: String, environment: [String: String], log: URL, newSession: Bool = false
    ) throws -> pid_t {
        try FileManager.default.createDirectory(at: log.deletingLastPathComponent(), withIntermediateDirectories: true)
        return try spawn(
            "/bin/sh", ["/bin/sh", "-c", command], in: directory, environment: environment, log: log,
            newSession: newSession
        )
    }

    public static func spawn(
        _ path: String, _ argv: [String], in directory: String, environment: [String: String], log: URL,
        newSession: Bool = false
    ) throws -> pid_t {
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, log.path, O_WRONLY | O_CREAT | O_APPEND, 0o644)
        posix_spawn_file_actions_adddup2(&actions, 1, 2)
        posix_spawn_file_actions_addchdir_np(&actions, directory)

        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        var flags = Int16(POSIX_SPAWN_SETSIGDEF | POSIX_SPAWN_SETSIGMASK | POSIX_SPAWN_CLOEXEC_DEFAULT)
        flags |= Int16(newSession ? POSIX_SPAWN_SETSID : POSIX_SPAWN_SETPGROUP)
        posix_spawnattr_setflags(&attributes, flags)
        posix_spawnattr_setpgroup(&attributes, 0)
        var none = sigset_t()
        sigemptyset(&none)
        posix_spawnattr_setsigmask(&attributes, &none)
        var all = sigset_t()
        sigfillset(&all)
        posix_spawnattr_setsigdefault(&attributes, &all)

        let cArgs = argv.map { strdup($0) } + [nil]
        let cEnv = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
        defer {
            cArgs.forEach { free($0) }
            cEnv.forEach { free($0) }
        }

        var pid: pid_t = 0
        let result = posix_spawn(&pid, path, &actions, &attributes, cArgs, cEnv)
        guard result == 0 else {
            throw SpawnError(description: "could not start \(argv.joined(separator: " ")): \(String(cString: strerror(result)))")
        }
        return pid
    }

    /// Sends `signal` to every process in the group. Returns false when the group no longer exists.
    @discardableResult
    public static func signalGroup(_ group: pid_t, _ signal: Int32) -> Bool {
        killpg(group, signal) == 0
    }

    public static func groupExists(_ group: pid_t) -> Bool {
        killpg(group, 0) == 0 || errno == EPERM
    }

    /// The environment every process starts from: a few basics from the daemon, and the caller's PATH.
    public static func baseEnvironment(path: String?) -> [String: String] {
        let inherited = ProcessInfo.processInfo.environment
        var env: [String: String] = [:]
        for key in ["HOME", "USER", "LOGNAME", "SHELL", "LANG", "LC_ALL", "TMPDIR", "SSH_AUTH_SOCK", "__CF_USER_TEXT_ENCODING"] {
            if let value = inherited[key] { env[key] = value }
        }
        env["PATH"] = path ?? inherited["PATH"] ?? "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
        env["DEV_STACK"] = "1"
        return env
    }
}
