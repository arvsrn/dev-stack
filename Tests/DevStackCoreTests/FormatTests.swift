import Foundation
import Testing
@testable import DevStackCore

@Suite struct FormatTests {
    func stack(_ state: String, checkout: String = "main", leases: [LeaseInfo] = [], stopsAt: Date? = nil) -> StackInfo {
        StackInfo(
            project: "runic", checkout: checkout, kind: checkout == "main" ? .main : .worktree,
            root: "/r/\(checkout)", host: "runic.localhost", state: state, message: nil,
            pinned: checkout == "main", followGit: checkout == "main", stopsAt: stopsAt,
            processes: [
                ProcessStatus(name: "client", state: state, pid: 1, port: 42001, url: "http://runic.localhost:42001", exitStatus: nil, log: "/l/client.log"),
                ProcessStatus(name: "desktop", state: state, pid: 2, port: nil, url: nil, exitStatus: nil, log: "/l/desktop.log"),
            ],
            leases: leases
        )
    }

    @Test func listsStacksByProject() {
        let now = Date()
        let text = Format.list([
            stack("running"),
            stack("running", checkout: "gradients", leases: [LeaseInfo(holder: "claude", pid: 812, since: now)]),
            stack("stopped", checkout: "old", stopsAt: nil),
        ], color: false, now: now)
        #expect(text == """
        runic
          ● main       running  http://runic.localhost:42001
              pinned · follows git
              ● client    running  :42001
              ● desktop   running  
          ● gradients  running  http://runic.localhost:42001
              held by claude (pid 812)
              ● client    running  :42001
              ● desktop   running  
          ○ old        stopped  
        """)
    }

    @Test func summarisesUp() {
        let text = Format.upSummary(stack("running", checkout: "gradients", leases: [LeaseInfo(holder: "opencode", pid: 9, since: Date())]), color: false)
        #expect(text.contains("runic/gradients is running"))
        #expect(text.contains("client   http://runic.localhost:42001"))
        #expect(text.contains("desktop  running, no port"))
        #expect(text.contains("Held by opencode (pid 9)"))
    }

    @Test func writesAStarterConfigThatLoads() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        FileManager.default.createFile(atPath: dir.path + "/pnpm-lock.yaml", contents: nil)
        let file = try Templates.writeConfig(in: dir.path, force: false)
        let config = try StackConfig.load(root: URL(fileURLWithPath: file).deletingLastPathComponent(), kind: .main)
        #expect(config.process("web")?.run == "pnpm dev --port ${port}")
        #expect(throws: ConfigError.self) { try Templates.writeConfig(in: dir.path, force: false) }
    }
}
