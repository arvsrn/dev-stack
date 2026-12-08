import DevStackCore
import Foundation

let usage = """
dev-stack: dev servers for every project and worktree, in one place.

Usage:
  dev-stack up [--hold | --holder <pid>] [--no-wait]
                                   Start this checkout's stack, or reuse it, and print its URLs.
                                   The caller holds a lease; the stack stops once all holders are gone.
                                   --hold keeps it until `dev-stack down`.
  dev-stack down [<project>[/<checkout>] | --all]
                                   Stop this checkout's stack, a named one, or all of them.
  dev-stack restart                Stop and start this checkout's stack.
  dev-stack ls [--json]            Every stack, every project.
  dev-stack logs [process] [-f] [-n <lines>]
                                   Show this checkout's logs.
  dev-stack url [process]          Print a process's URL.
  dev-stack open [process]         Open a process's URL in the browser.
  dev-stack release                Drop your lease without stopping anything.
  dev-stack init                   Write a starter dev-stack.toml.
  dev-stack install | uninstall    Start the daemon (and menu bar item) at login, or stop doing so.
  dev-stack daemon [--no-menu]     Run the daemon in the foreground.
  dev-stack quit                   Stop every stack and the daemon.

Config: dev-stack.toml at the root of the repository. See https://github.com/arvsrn/dev-stack
"""

let paths = Paths()
var args = Array(CommandLine.arguments.dropFirst())
let command = args.isEmpty ? "help" : args.removeFirst()
let color = isatty(STDOUT_FILENO) != 0 && ProcessInfo.processInfo.environment["NO_COLOR"] == nil

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("dev-stack: \(message)\n".utf8))
    exit(1)
}

func flag(_ name: String) -> Bool {
    guard let i = args.firstIndex(of: name) else { return false }
    args.remove(at: i)
    return true
}

func option(_ name: String) -> String? {
    guard let i = args.firstIndex(of: name) else { return nil }
    guard i + 1 < args.count else { fail("\(name) needs a value") }
    let value = args[i + 1]
    args.removeSubrange(i...(i + 1))
    return value
}

func noMoreArgs() {
    if let extra = args.first { fail("unexpected argument \"\(extra)\". Run `dev-stack help`.") }
}

var executable: String {
    let path = Bundle.main.executablePath ?? CommandLine.arguments[0]
    return URL(fileURLWithPath: path).resolvingSymlinksInPath().path
}

func send(_ request: Request) -> Response {
    do {
        try Client.ensureDaemon(paths: paths, executable: executable)
        return try Client.send(request, paths: paths)
    } catch {
        fail(String(describing: error))
    }
}

func request(_ command: Request.Command, _ configure: (inout Request) -> Void = { _ in }) -> Request {
    var r = Request(command: command)
    r.directory = FileManager.default.currentDirectoryPath
    r.path = ProcessInfo.processInfo.environment["PATH"]
    configure(&r)
    return r
}

/// The stack for the current directory, from the daemon's list.
func currentStack() -> StackInfo {
    let checkout: Checkout
    do { checkout = try Checkout.find(from: FileManager.default.currentDirectoryPath) } catch {
        fail(String(describing: error))
    }
    let response = send(Request(command: .ls))
    if let stack = response.stacks?.first(where: { $0.root == checkout.root }) { return stack }
    fail("this checkout has no stack yet. Start it with `dev-stack up`.")
}

func process(_ stack: StackInfo, _ name: String?) -> ProcessStatus {
    if let name {
        guard let p = stack.processes.first(where: { $0.name == name }) else {
            fail("no process \"\(name)\". Processes: \(stack.processes.map(\.name).joined(separator: ", "))")
        }
        return p
    }
    guard let p = stack.processes.first(where: { $0.url != nil }) else { fail("no process in this stack has a port") }
    return p
}

switch command {
case "up":
    let hold = flag("--hold")
    let wait = !flag("--no-wait")
    let holderArg = option("--holder")
    noMoreArgs()
    let response = send(request(.up) { r in
        r.wait = wait
        if hold {
            r.hold = true
            r.holderName = "dev-stack up --hold"
        } else if let holderArg {
            guard let pid = Int32(holderArg), ProcessTree.isAlive(pid) else { fail("--holder \(holderArg) is not a running process") }
            r.holderPid = pid
            r.holderName = ProcessTree.name(of: pid) ?? "pid \(pid)"
        } else if let holder = ProcessTree.leaseHolder(startingAt: getpid()) {
            r.holderPid = holder.pid
            r.holderName = holder.name
        } else {
            r.hold = true
            r.holderName = "dev-stack up"
        }
    })
    if let stack = response.stacks?.first { print(Format.upSummary(stack, color: color)) }
    if !response.ok { fail(response.error ?? "failed") }

case "down":
    let all = flag("--all")
    let target = args.first
    if target != nil { args.removeFirst() }
    noMoreArgs()
    let response = send(request(.down) { r in
        r.all = all
        r.target = target
    })
    guard response.ok else { fail(response.error ?? "failed") }
    print(response.message ?? "Stopped.")

case "restart":
    noMoreArgs()
    let response = send(request(.restart))
    if let stack = response.stacks?.first { print(Format.upSummary(stack, color: color)) }
    if !response.ok { fail(response.error ?? "failed") }

case "ls", "status", "ps":
    let json = flag("--json")
    noMoreArgs()
    let response = send(Request(command: .ls))
    guard response.ok else { fail(response.error ?? "failed") }
    if json {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
        print(String(decoding: try! encoder.encode(response.stacks ?? []), as: UTF8.self))
    } else {
        print(Format.list(response.stacks ?? [], color: color))
    }

case "logs", "log":
    let follow = flag("-f") || flag("--follow")
    let lines = option("-n") ?? "80"
    let name = args.first
    if name != nil { args.removeFirst() }
    noMoreArgs()
    let stack = currentStack()
    var files: [String]
    if let name {
        files = [process(stack, name).log]
    } else {
        files = stack.processes.map(\.log)
        let setup = URL(fileURLWithPath: stack.processes.first?.log ?? "").deletingLastPathComponent()
            .appendingPathComponent("setup.log").path
        if FileManager.default.fileExists(atPath: setup) { files.insert(setup, at: 0) }
    }
    files = files.filter { FileManager.default.fileExists(atPath: $0) }
    guard !files.isEmpty else { fail("no logs yet") }
    let argv = ["tail", "-n", lines] + (follow ? ["-F"] : []) + files
    let cArgs = argv.map { strdup($0) } + [nil]
    execv("/usr/bin/tail", cArgs)
    fail("could not run tail")

case "url":
    let name = args.first
    if name != nil { args.removeFirst() }
    noMoreArgs()
    print(process(currentStack(), name).url!)

case "open":
    let name = args.first
    if name != nil { args.removeFirst() }
    noMoreArgs()
    let url = process(currentStack(), name).url!
    let open = Process()
    open.executableURL = URL(fileURLWithPath: "/usr/bin/open")
    open.arguments = [url]
    try? open.run()
    open.waitUntilExit()

case "release":
    let all = flag("--all")
    let holderArg = option("--holder")
    noMoreArgs()
    let pid = holderArg.flatMap(Int32.init) ?? ProcessTree.leaseHolder(startingAt: getpid())?.pid
    let response = send(request(.release) { r in
        r.holderPid = pid
        if all { r.directory = nil }
    })
    guard response.ok else { fail(response.error ?? "failed") }
    print(response.message ?? "Released.")

case "init":
    let force = flag("--force")
    noMoreArgs()
    do {
        let file = try Templates.writeConfig(in: FileManager.default.currentDirectoryPath, force: force)
        print("Wrote \(file). Edit the run commands, then run `dev-stack up`.")
    } catch {
        fail(String(describing: error))
    }

case "install":
    noMoreArgs()
    do {
        print(try LaunchAgent.install(executable: executable, paths: paths))
    } catch {
        fail(String(describing: error))
    }

case "uninstall":
    noMoreArgs()
    print(LaunchAgent.uninstall())

case "daemon":
    let menu = !flag("--no-menu")
    noMoreArgs()
    DaemonMain.run(paths: paths, menu: menu)

case "menu-preview":
    // Not in the help: prints the menu bar's menu as text, from the running daemon.
    noMoreArgs()
    let response = send(Request(command: .ls))
    print(MenuBar.shared.preview(response.stacks ?? []))

case "quit":
    noMoreArgs()
    guard Client.isRunning(paths: paths) else {
        print("The daemon is not running.")
        exit(0)
    }
    let response = (try? Client.send(Request(command: .quit), paths: paths)) ?? .failure("no answer")
    print(response.message ?? response.error ?? "")

case "version", "--version", "-v":
    print("dev-stack \(DevStack.version)")

case "help", "--help", "-h":
    print(usage)

default:
    fail("unknown command \"\(command)\". Run `dev-stack help`.")
}
