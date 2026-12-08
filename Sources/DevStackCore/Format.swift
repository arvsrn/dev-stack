import Foundation

/// Text output for the command line.
public enum Format {
    static func paint(_ text: String, _ code: String, _ on: Bool) -> String {
        on ? "\u{1B}[\(code)m\(text)\u{1B}[0m" : text
    }

    static func dot(_ state: String, _ color: Bool) -> String {
        switch state {
        case "running": paint("●", "32", color)
        case "starting", "waiting", "stopping": paint("●", "33", color)
        case "partial": paint("◐", "33", color)
        case "failed", "crashed": paint("●", "31", color)
        default: paint("○", "2", color)
        }
    }

    static func pad(_ s: String, _ width: Int) -> String {
        s.count >= width ? s + " " : s + String(repeating: " ", count: width - s.count)
    }

    public static func holders(_ stack: StackInfo) -> String {
        stack.leases.map { lease in lease.pid.map { "\(lease.holder) (pid \($0))" } ?? lease.holder }
            .joined(separator: ", ")
    }

    /// What `up` and `restart` print.
    public static func upSummary(_ stack: StackInfo, color: Bool) -> String {
        var lines: [String] = []
        let title = "\(stack.project)/\(stack.checkout)"
        switch stack.state {
        case "running": lines.append("\(dot("running", color)) \(paint(title, "1", color)) is running")
        case "partial": lines.append("\(dot("partial", color)) \(paint(title, "1", color)) is partly running")
        case "starting": lines.append("\(dot("starting", color)) \(paint(title, "1", color)) is starting")
        default: lines.append("\(dot(stack.state, color)) \(paint(title, "1", color)) is \(stack.state)")
        }
        let width = (stack.processes.map(\.name.count).max() ?? 0) + 2
        for p in stack.processes {
            let detail = p.url ?? (p.state == "running" ? "running, no port" : p.state)
            lines.append("  \(pad(p.name, width))\(detail)\(p.url != nil && p.state != "running" ? "  (\(p.state))" : "")")
        }
        if let message = stack.message { lines.append(paint(message, "2", color)) }
        if stack.pinned {
            lines.append(paint("Pinned: it keeps running until `dev-stack down`.", "2", color))
        } else if !stack.leases.isEmpty {
            lines.append(paint("Held by \(holders(stack)). It stops once no holder is left.", "2", color))
        }
        if stack.state == "running" || stack.state == "partial" {
            lines.append(paint("Logs: dev-stack logs [process] · Stop: dev-stack down", "2", color))
        }
        return lines.joined(separator: "\n")
    }

    /// What `ls` prints: every stack grouped by project.
    public static func list(_ stacks: [StackInfo], color: Bool, now: Date = Date()) -> String {
        guard !stacks.isEmpty else { return "No stacks yet. Run `dev-stack up` in a project with a dev-stack.toml." }
        var lines: [String] = []
        var project: String?
        let nameWidth = (stacks.map(\.checkout.count).max() ?? 0) + 2
        for stack in stacks {
            if stack.project != project {
                if project != nil { lines.append("") }
                lines.append(paint(stack.project, "1", color))
                project = stack.project
            }
            var notes: [String] = []
            if stack.pinned { notes.append("pinned") }
            if stack.followGit { notes.append("follows git") }
            if !stack.leases.isEmpty { notes.append("held by \(holders(stack))") }
            if let stopsAt = stack.stopsAt {
                notes.append("stops in \(max(0, Int(stopsAt.timeIntervalSince(now).rounded())))s")
            }
            let url = stack.isActive ? (stack.primaryURL ?? "") : ""
            lines.append("  \(dot(stack.state, color)) \(pad(stack.checkout, nameWidth))\(pad(stack.state, 9))\(url)")
            if !notes.isEmpty { lines.append("      " + paint(notes.joined(separator: " · "), "2", color)) }
            if stack.isActive {
                for p in stack.processes {
                    let where_ = p.port.map { ":\($0)" } ?? ""
                    lines.append("      \(dot(p.state, color)) \(pad(p.name, 10))\(pad(p.state, 9))\(where_)")
                }
            }
            if let message = stack.message, stack.state != "running" {
                lines.append("      " + paint(message, "2", color))
            }
        }
        return lines.joined(separator: "\n")
    }
}

public enum Templates {
    /// Writes a starter dev-stack.toml at the top of the checkout containing `directory`.
    public static func writeConfig(in directory: String, force: Bool) throws -> String {
        let root = git(["rev-parse", "--show-toplevel"], in: directory) ?? directory
        let file = URL(fileURLWithPath: root).appendingPathComponent(StackConfig.fileName)
        if FileManager.default.fileExists(atPath: file.path) && !force {
            throw ConfigError("\(file.path) already exists. Pass --force to replace it.")
        }
        let exists = { (name: String) in FileManager.default.fileExists(atPath: root + "/" + name) }
        let runner: String
        if exists("pnpm-lock.yaml") { runner = "pnpm dev --port ${port}" }
        else if exists("bun.lock") || exists("bun.lockb") { runner = "bun run dev --port ${port}" }
        else if exists("yarn.lock") { runner = "yarn dev --port ${port}" }
        else if exists("package.json") { runner = "npm run dev -- --port ${port}" }
        else { runner = "./dev-server --port ${port}" }

        let text = """
        # What `dev-stack up` runs for this project. https://github.com/arvsrn/dev-stack
        #
        # ${port} is this process's port; ${other.url} is another process's URL.
        # Every process also gets PORT and DEV_STACK_<NAME>_PORT / _URL in its environment.

        [process.web]
        run  = "\(runner)"
        port = "auto"

        # [process.api]
        # run   = "npm run api"
        # port  = "auto"
        # env   = { PORT = "${port}" }

        # [process.app]
        # run     = "npm run app"
        # needs   = ["web"]       # start once web is ready
        # on_exit = "stop-stack"  # quitting the app stops the whole stack

        # [main]                  # the main checkout
        # pinned = true           # keep running with no one using it
        # follow_git = true       # restart when HEAD moves (after a pull)

        # [worktree]              # every git worktree
        # idle = "30s"            # stop 30s after the last user goes

        # Personal overrides go in dev-stack.local.toml (keep it out of git).

        """
        try text.write(to: file, atomically: true, encoding: .utf8)
        return file.path
    }
}
