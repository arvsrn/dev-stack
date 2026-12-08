import Darwin
import Foundation

/// Reads the process table, to find who should hold a lease.
public enum ProcessTree {
    public static func parent(of pid: Int32) -> Int32? {
        info(pid).map { $0.kp_eproc.e_ppid }
    }

    /// The short command name (up to 16 characters, as the kernel stores it).
    public static func name(of pid: Int32) -> String? {
        guard var info = info(pid) else { return nil }
        return withUnsafePointer(to: &info.kp_proc.p_comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
        }
    }

    public static func isAlive(_ pid: Int32) -> Bool {
        pid > 0 && (kill(pid, 0) == 0 || errno == EPERM)
    }

    /// Commands that only pass work along and exit with it: a lease held by one of them would end too soon.
    public static let passThrough: Set<String> = [
        "sh", "bash", "zsh", "fish", "dash", "ksh", "tcsh", "csh", "nu",
        "env", "timeout", "gtimeout", "nohup", "xargs", "script", "time", "caffeinate",
        "dev-stack", "login", "sudo",
    ]

    /// Walks up from `pid` past shells and wrappers to the first process that will outlive the command:
    /// an agent's process for an agent's Bash tool, the terminal app for a person.
    public static func leaseHolder(startingAt pid: Int32) -> (pid: Int32, name: String)? {
        var current = pid
        for _ in 0..<32 {
            guard let parent = parent(of: current), parent > 1 else { return nil }
            let name = name(of: parent) ?? "?"
            if !passThrough.contains(name.lowercased()) && !name.hasPrefix("-") { return (parent, name) }
            current = parent
        }
        return nil
    }

    private static func info(_ pid: Int32) -> kinfo_proc? {
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        guard sysctl(&mib, u_int(mib.count), &info, &size, nil, 0) == 0, size > 0 else { return nil }
        return info
    }
}
