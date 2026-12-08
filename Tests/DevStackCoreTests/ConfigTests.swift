import Foundation
import Testing
@testable import DevStackCore

@Suite struct ConfigTests {
    let runic = """
    name = "Runic"

    [process.server]
    run  = "pnpm --filter @runic/server dev"
    port = "auto"
    env  = { PORT = "${port}" }

    [process.client]
    run  = "next dev --port ${port}"
    port = 3000

    [process.desktop]
    run     = "pnpm --filter @runic/desktop dev"
    needs   = ["client", "server"]
    on_exit = "stop-stack"

    [main]
    pinned     = true
    follow_git = true
    process.desktop.on_exit = "nothing"

    [worktree]
    idle = "2m"
    """

    @Test func resolvesTheMainSection() throws {
        let config = try StackConfig.resolve(try TOML.parse(runic), kind: .main)
        #expect(config.name == "runic")
        #expect(config.processes.map(\.name) == ["server", "client", "desktop"])
        #expect(config.pinned)
        #expect(config.followGit)
        #expect(config.idle == 30)
        #expect(config.process("desktop")?.onExit == .nothing)
        #expect(config.process("server")?.port == .auto)
        #expect(config.process("client")?.port == .fixed(3000))
    }

    @Test func resolvesTheWorktreeSection() throws {
        let config = try StackConfig.resolve(try TOML.parse(runic), kind: .worktree)
        #expect(!config.pinned)
        #expect(!config.followGit)
        #expect(config.idle == 120)
        #expect(config.process("desktop")?.onExit == .stopStack)
        #expect(config.process("desktop")?.onCrash == .stopStack)
    }

    @Test func onCrashCanDifferFromOnExit() throws {
        let config = try StackConfig.resolve(try TOML.parse("""
        [process.web]
        run = "x"
        on_exit = "stop-stack"
        on_crash = "restart"
        """), kind: .main)
        #expect(config.process("web")?.onExit == .stopStack)
        #expect(config.process("web")?.onCrash == .restart)
    }

    @Test func idleNeverKeepsTheStack() throws {
        let config = try StackConfig.resolve(try TOML.parse("idle = \"never\"\n[process.web]\nrun = \"x\""), kind: .main)
        #expect(config.idle == nil)
    }

    @Test func ordersProcessesAfterWhatTheyNeed() throws {
        let config = try StackConfig.resolve(try TOML.parse("""
        [process.desktop]
        run = "a"
        needs = ["client"]
        [process.client]
        run = "b"
        needs = ["server"]
        [process.server]
        run = "c"
        """), kind: .main)
        #expect(try StackConfig.startOrder(config.processes).map(\.name) == ["server", "client", "desktop"])
    }

    @Test(arguments: [
        ("[process.web]\nrun = \"x\"\nprot = 3", "Unknown key \"prot\""),
        ("[process.web]\nrun = \"x\"\nneeds = [\"db\"]", "needs \"db\""),
        ("[process.a]\nrun = \"x\"\nneeds = [\"b\"]\n[process.b]\nrun = \"y\"\nneeds = [\"a\"]", "loop"),
        ("[process.web]\nrun = \"x\"\non_exit = \"explode\"", "on_exit must be one of"),
        ("[process.web]\nrun = \"x\"\nport = \"any\"", "port must be"),
        ("[process.web]\ncwd = \"x\"", "needs a run command"),
        ("name = \"x\"", "at least one process"),
        ("idle = \"soon\"\n[process.web]\nrun = \"x\"", "idle must be"),
    ])
    func explainsMistakes(toml: String, message: String) throws {
        do {
            _ = try StackConfig.resolve(try TOML.parse(toml), kind: .main)
            Issue.record("expected an error containing \(message)")
        } catch let error as ConfigError {
            #expect(error.message.contains(message), "\(error.message)")
        }
    }

    @Test func localFileOverridesTheCommittedOne() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        try runic.write(to: dir.appendingPathComponent("dev-stack.toml"), atomically: true, encoding: .utf8)
        try "worktree.process.desktop.on_exit = \"nothing\"\n"
            .write(to: dir.appendingPathComponent("dev-stack.local.toml"), atomically: true, encoding: .utf8)

        let config = try StackConfig.load(root: dir, kind: .worktree)
        #expect(config.process("desktop")?.onExit == .nothing)
    }

    @Test func hostCanBeSetPerKindOfCheckout() throws {
        let toml = try TOML.parse("""
        host = "${checkout}.${project}.test"
        [main]
        host = "localhost"
        [process.web]
        run = "x"
        """)
        let wt = Checkout(root: "/w", mainRoot: "/m", kind: .worktree, name: "login")
        let main = Checkout(root: "/m", mainRoot: "/m", kind: .main, name: "main")
        #expect(try wt.host(project: "app", config: StackConfig.resolve(toml, kind: .worktree)) == "login.app.test")
        #expect(try main.host(project: "app", config: StackConfig.resolve(toml, kind: .main)) == "localhost")
    }

    @Test func durations() {
        #expect(Duration.seconds("30s") == 30)
        #expect(Duration.seconds("5m") == 300)
        #expect(Duration.seconds("2h") == 7200)
        #expect(Duration.seconds("45") == 45)
        #expect(Duration.seconds("soon") == nil)
    }

    @Test func slugs() {
        #expect(slug("Gradients Port") == "gradients-port")
        #expect(slug("feature/Vector_Inspector!") == "feature-vector-inspector")
        #expect(slug("--x--") == "x")
    }
}

@Suite struct InterpolationTests {
    let checkout = Checkout(root: "/p/wt", mainRoot: "/p/runic", kind: .worktree, name: "gradients")

    @Test func expandsReferences() throws {
        let host = checkout.host(project: "runic")
        #expect(host == "gradients.runic.localhost")
        let vars = Interpolation.variables(
            project: "runic", checkout: checkout, host: host, ports: ["server": 4100, "client": 3100], process: "client"
        )
        #expect(try Interpolation.expand("next dev --port ${port}", vars, in: "x") == "next dev --port 3100")
        #expect(try Interpolation.expand("${server.url}/mcp", vars, in: "x") == "http://gradients.runic.localhost:4100/mcp")
        #expect(try Interpolation.expand("${checkout}@${project}", vars, in: "x") == "gradients@runic")
    }

    @Test func rejectsUnknownReferences() {
        #expect(throws: ConfigError.self) { try Interpolation.expand("${nope}", [:], in: "x") }
        #expect(throws: ConfigError.self) { try Interpolation.expand("${open", [:], in: "x") }
    }

    @Test func envNames() {
        #expect(Interpolation.envName("web-app", "PORT") == "DEV_STACK_WEB_APP_PORT")
    }
}

@Suite struct CheckoutTests {
    @Test func findsMainAndWorktreeCheckouts() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).path
        let repo = base + "/Proj"
        try FileManager.default.createDirectory(atPath: repo, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: base) }
        func run(_ args: [String], in dir: String) {
            #expect(git(args, in: dir) != nil, "git \(args)")
        }
        run(["init", "-q", "-b", "main"], in: repo)
        run(["-c", "user.name=t", "-c", "user.email=t@t", "commit", "-q", "--allow-empty", "-m", "x"], in: repo)
        run(["worktree", "add", "-q", "-b", "feature/Fancy", base + "/wt"], in: repo)

        let main = try Checkout.find(from: repo)
        #expect(main.kind == .main)
        #expect(main.name == "main")
        #expect(main.host(project: "proj") == "proj.localhost")

        let wt = try Checkout.find(from: base + "/wt")
        #expect(wt.kind == .worktree)
        #expect(wt.name == "fancy")
        #expect(URL(fileURLWithPath: wt.mainRoot).resolvingSymlinksInPath().path
            == URL(fileURLWithPath: main.root).resolvingSymlinksInPath().path)
        #expect(wt.host(project: "proj") == "fancy.proj.localhost")
    }
}
