import Foundation

/// Starts the daemon at login through launchd.
public enum LaunchAgent {
    public static let label = "dev.dev-stack.daemon"

    public static var plist: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(label).plist")
    }

    public static func install(executable: String, paths: Paths) throws -> String {
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try writePlist(executable: executable, paths: paths)
        let result = launchctl(["bootstrap", "gui/\(getuid())", plist.path])
        guard result.status == 0 || Client.isRunning(paths: paths) else {
            throw ConfigError("launchctl could not load \(plist.path): \(result.output)")
        }
        return "Dev Stack will start at login (\(plist.path)).\nThe daemon runs \(executable)."
    }

    /// Writes the LaunchAgent without loading it: launchd picks it up at the next login.
    @discardableResult
    public static func writePlist(executable: String, paths: Paths) throws -> URL {
        try paths.ensure()
        let environment = ["PATH": ProcessInfo.processInfo.environment["PATH"] ?? "/usr/bin:/bin"]
        let contents: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, "daemon"],
            "RunAtLoad": true,
            // Restart after a crash, but not after `dev-stack quit` or a second daemon finding the first.
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive",
            "StandardOutPath": paths.daemonLog.path,
            "StandardErrorPath": paths.daemonLog.path,
            "EnvironmentVariables": environment,
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: contents, format: .xml, options: 0)
        try FileManager.default.createDirectory(at: plist.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: plist, options: .atomic)
        return plist
    }

    public static func uninstall() -> String {
        guard FileManager.default.fileExists(atPath: plist.path) else { return "Dev Stack was not set to start at login." }
        _ = launchctl(["bootout", "gui/\(getuid())/\(label)"])
        try? FileManager.default.removeItem(at: plist)
        return "Dev Stack will no longer start at login. Its daemon stopped, along with every stack."
    }

    static func launchctl(_ args: [String]) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        process.arguments = args
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = pipe
        guard (try? process.run()) != nil else { return (-1, "could not run launchctl") }
        let output = String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        process.waitUntilExit()
        return (process.terminationStatus, output.trimmingCharacters(in: .whitespacesAndNewlines))
    }
}
