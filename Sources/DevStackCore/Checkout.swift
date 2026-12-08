import Foundation

/// A git checkout that has a `dev-stack.toml`: a project's main folder or one of its worktrees.
public struct Checkout: Equatable, Sendable, Codable {
    /// Top of the checkout's working tree.
    public var root: String
    /// Top of the project's main working tree (equal to `root` for the main checkout).
    public var mainRoot: String
    public var kind: CheckoutKind
    /// `main` for the main checkout, otherwise the branch (or folder) name as a slug.
    public var name: String

    public var id: String { root }

    public init(root: String, mainRoot: String, kind: CheckoutKind, name: String) {
        self.root = root
        self.mainRoot = mainRoot
        self.kind = kind
        self.name = name
    }

    /// Works out the checkout that contains `directory`, using git.
    public static func find(from directory: String) throws -> Checkout {
        guard let root = git(["rev-parse", "--show-toplevel"], in: directory) else {
            throw ConfigError("\(directory) is not inside a git checkout.")
        }
        guard let gitDir = git(["rev-parse", "--absolute-git-dir"], in: root),
              let commonRaw = git(["rev-parse", "--git-common-dir"], in: root)
        else { throw ConfigError("Could not read git metadata in \(root).") }

        let commonDir = URL(fileURLWithPath: commonRaw, relativeTo: URL(fileURLWithPath: root, isDirectory: true))
            .standardizedFileURL.path
        let isMain = URL(fileURLWithPath: gitDir).standardizedFileURL.path == commonDir
        let mainRoot = isMain ? root : URL(fileURLWithPath: commonDir).deletingLastPathComponent().path

        let name: String
        if isMain {
            name = "main"
        } else {
            let branch = git(["symbolic-ref", "--quiet", "--short", "HEAD"], in: root)
            let raw = branch.map { $0.split(separator: "/").last.map(String.init) ?? $0 }
                ?? URL(fileURLWithPath: root).lastPathComponent
            let s = slug(raw)
            name = s.isEmpty || s == "main" ? slug(URL(fileURLWithPath: root).lastPathComponent) : s
        }
        return Checkout(root: root, mainRoot: mainRoot, kind: isMain ? .main : .worktree, name: name)
    }

    /// The project's name: the config's `name`, or the main checkout's folder name.
    public func projectName(_ config: StackConfig) -> String {
        config.name ?? slug(URL(fileURLWithPath: mainRoot).lastPathComponent)
    }

    public func loadConfig() throws -> StackConfig {
        try StackConfig.load(
            root: URL(fileURLWithPath: root),
            kind: kind,
            fallbackLocalDirectory: kind == .worktree ? URL(fileURLWithPath: mainRoot) : nil
        )
    }

    /// `<project>.localhost` for the main checkout, `<checkout>.<project>.localhost` for a worktree.
    public func host(project: String) -> String {
        kind == .main ? "\(project).localhost" : "\(name).\(project).localhost"
    }

    /// The config's `host` with ${checkout} and ${project} filled in, or the default name.
    public func host(project: String, config: StackConfig) throws -> String {
        guard let template = config.host else { return host(project: project) }
        return try Interpolation.expand(template, ["checkout": name, "project": project], in: "host")
    }

    /// The commit `HEAD` points at, or nil when git can't say.
    public func head() -> String? { git(["rev-parse", "HEAD"], in: root) }
}

/// Runs git and returns its trimmed output, or nil if it failed.
func git(_ args: [String], in directory: String) -> String? {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", directory] + args
    let out = Pipe()
    process.standardOutput = out
    process.standardError = FileHandle.nullDevice
    do { try process.run() } catch { return nil }
    let data = out.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else { return nil }
    return String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
}
