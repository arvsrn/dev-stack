import Testing
@testable import DevStackCore

@Suite struct TOMLTests {
    @Test func readsTablesDottedKeysAndValues() throws {
        let doc = try TOML.parse("""
        # a comment
        name = "runic"   # trailing comment

        [process.server]
        run = 'pnpm dev'
        port = "auto"
        ready = 1_200
        env = { PORT = "${port}", "QUOTED KEY" = "x\\ty" }
        needs = [
          "client",   # why
          "db",
        ]

        [main]
        pinned = true
        process.desktop.on_exit = "nothing"
        """)

        #expect(doc["name"] == .string("runic"))
        #expect(doc.value(at: ["process", "server", "run"]) == .string("pnpm dev"))
        #expect(doc.value(at: ["process", "server", "ready"]) == .integer(1200))
        #expect(doc.value(at: ["process", "server", "env", "PORT"]) == .string("${port}"))
        #expect(doc.value(at: ["process", "server", "env", "QUOTED KEY"]) == .string("x\ty"))
        #expect(doc.value(at: ["process", "server", "needs"]) == .array([.string("client"), .string("db")]))
        #expect(doc.value(at: ["main", "pinned"]) == .boolean(true))
        #expect(doc.value(at: ["main", "process", "desktop", "on_exit"]) == .string("nothing"))
    }

    @Test func keepsKeyOrder() throws {
        let doc = try TOML.parse("""
        [process.server]
        run = "a"
        [process.client]
        run = "b"
        [process.desktop]
        run = "c"
        """)
        #expect(doc.value(at: ["process"])?.table?.keys == ["server", "client", "desktop"])
    }

    @Test func mergesTablesKeyByKey() throws {
        let base = try TOML.parse("""
        [process.server]
        run = "a"
        port = "auto"
        [main]
        pinned = false
        """)
        let local = try TOML.parse("""
        process.server.port = 4000
        main.pinned = true
        """)
        let merged = base.merged(with: local)
        #expect(merged.value(at: ["process", "server", "run"]) == .string("a"))
        #expect(merged.value(at: ["process", "server", "port"]) == .integer(4000))
        #expect(merged.value(at: ["main", "pinned"]) == .boolean(true))
    }

    @Test func reportsTheLineOfAnError() {
        #expect(throws: TOMLError(line: 3, message: "\"auto\" is not a value; strings need quotes")) {
            try TOML.parse("""
            [process.server]
            run = "a"
            port = auto
            """)
        }
    }

    @Test func rejectsDuplicates() {
        #expect(throws: TOMLError.self) { try TOML.parse("a = 1\na = 2") }
        #expect(throws: TOMLError.self) { try TOML.parse("[x]\n[x]") }
        #expect(throws: TOMLError.self) { try TOML.parse("a = 1\n[a]") }
    }

    @Test func rejectsWhatItDoesNotSupport() {
        #expect(throws: TOMLError.self) { try TOML.parse("[[x]]") }
        #expect(throws: TOMLError.self) { try TOML.parse("a = \"\"\"\nb\n\"\"\"") }
    }
}
