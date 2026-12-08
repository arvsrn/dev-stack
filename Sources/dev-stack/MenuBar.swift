import AppKit
import DevStackCore

/// The menu bar item: every stack of every project, with the actions you'd otherwise need a terminal for.
final class MenuBar: NSObject, NSMenuDelegate {
    static let shared = MenuBar()

    private var daemon: Daemon!
    private var quit: (() -> Void)!
    /// Where the menu reads stacks from: the daemon, or a list given for a preview.
    private var stacks: () -> [StackInfo] = { [] }
    private var item: NSStatusItem!
    private let menu = NSMenu()

    func attach(to daemon: Daemon, quit: @escaping () -> Void) {
        self.daemon = daemon
        self.quit = quit
        self.stacks = { daemon.list() }
        item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        menu.delegate = self
        menu.autoenablesItems = false
        item.menu = menu
        daemon.onChange = { [weak self] in self?.updateButton() }
        updateButton()
    }

    // MARK: Button

    func updateButton() {
        guard let button = item?.button else { return }
        let stacks = self.stacks()
        let active = stacks.filter(\.isActive)
        let failing = stacks.contains { $0.state == "failed" || $0.state == "partial" }
        let symbol = active.isEmpty ? "square.stack.3d.up" : "square.stack.3d.up.fill"
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: "Dev Stack")
        image?.isTemplate = true
        button.image = image
        button.imagePosition = .imageLeading
        button.title = active.isEmpty ? "" : " \(active.count)\(failing ? "!" : "")"
        button.toolTip = active.isEmpty ? "Dev Stack: nothing running" : "Dev Stack: \(active.count) running"
    }

    // MARK: Menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        let stacks = self.stacks()

        if stacks.isEmpty {
            menu.addItem(disabled("No stacks yet"))
            menu.addItem(disabled("Run `dev-stack up` in a project with a dev-stack.toml"))
        }

        var project: String?
        for stack in stacks {
            if stack.project != project {
                if project != nil { menu.addItem(.separator()) }
                menu.addItem(NSMenuItem.sectionHeader(title: stack.project))
                project = stack.project
            }
            menu.addItem(stackItem(stack))
        }

        menu.addItem(.separator())
        if stacks.contains(where: \.isActive) {
            menu.addItem(action("Stop All", #selector(stopAll)))
        }
        let login = action("Start at Login", #selector(toggleLogin))
        login.state = FileManager.default.fileExists(atPath: LaunchAgent.plist.path) ? .on : .off
        menu.addItem(login)
        menu.addItem(action("Quit Dev Stack", #selector(quitApp), key: "q"))
    }

    func stackItem(_ stack: StackInfo) -> NSMenuItem {
        let item = NSMenuItem()
        let title = NSMutableAttributedString(string: stack.checkout, attributes: [.font: NSFont.menuFont(ofSize: 0)])
        let detail = summary(stack)
        if !detail.isEmpty {
            title.append(NSAttributedString(string: "  " + detail, attributes: [
                .font: NSFont.menuFont(ofSize: NSFont.smallSystemFontSize),
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        item.attributedTitle = title
        item.image = dot(stack.state)

        let sub = NSMenu()
        sub.autoenablesItems = false
        if stack.isActive {
            for p in stack.processes {
                if let url = p.url {
                    let open = action("Open \(p.name)", #selector(openURL(_:)))
                    open.representedObject = url
                    open.toolTip = url
                    open.image = dot(p.state)
                    sub.addItem(open)
                } else {
                    let row = disabled("\(p.name): \(p.state)")
                    row.image = dot(p.state)
                    sub.addItem(row)
                }
            }
            sub.addItem(.separator())
        }

        for line in details(stack) { sub.addItem(disabled(line)) }
        if !details(stack).isEmpty { sub.addItem(.separator()) }

        if stack.isActive {
            sub.addItem(action("Restart", #selector(restart(_:)), object: stack.root))
            sub.addItem(action("Stop", #selector(stop(_:)), object: stack.root))
        } else {
            sub.addItem(action("Start", #selector(start(_:)), object: stack.root))
        }
        if let url = stack.primaryURL {
            sub.addItem(action("Copy URL", #selector(copyURL(_:)), object: url))
        }

        let logs = NSMenuItem(title: "Logs", action: nil, keyEquivalent: "")
        let logsMenu = NSMenu()
        for p in stack.processes {
            logsMenu.addItem(action(p.name, #selector(openLog(_:)), object: p.log))
        }
        logsMenu.addItem(.separator())
        if let dir = stack.processes.first.map({ URL(fileURLWithPath: $0.log).deletingLastPathComponent().path }) {
            logsMenu.addItem(action("Show in Finder", #selector(reveal(_:)), object: dir))
        }
        logs.submenu = logsMenu
        sub.addItem(logs)
        sub.addItem(action("Reveal Checkout in Finder", #selector(reveal(_:)), object: stack.root))

        item.submenu = sub
        return item
    }

    func summary(_ stack: StackInfo) -> String {
        switch stack.state {
        case "running":
            if let url = stack.primaryURL { return url.replacingOccurrences(of: "http://", with: "") }
            return "running"
        case "stopped": return ""
        default: return stack.state
        }
    }

    func details(_ stack: StackInfo) -> [String] {
        var lines: [String] = []
        var flags: [String] = []
        if stack.pinned { flags.append("Pinned") }
        if stack.followGit { flags.append("follows git") }
        if !flags.isEmpty { lines.append(flags.joined(separator: " · ")) }
        if !stack.leases.isEmpty { lines.append("Held by \(Format.holders(stack))") }
        if let stopsAt = stack.stopsAt {
            lines.append("Stops in \(max(0, Int(stopsAt.timeIntervalSinceNow.rounded())))s unless someone uses it")
        }
        if let message = stack.message { lines.append(message.count > 90 ? String(message.prefix(89)) + "…" : message) }
        return lines
    }

    /// Builds the menu for `stacks` and returns it as indented text, for checking it without a screen.
    func preview(_ list: [StackInfo]) -> String {
        stacks = { list }
        menuNeedsUpdate(menu)
        func render(_ menu: NSMenu, _ depth: Int) -> [String] {
            menu.items.flatMap { item -> [String] in
                let pad = String(repeating: "    ", count: depth)
                if item.isSeparatorItem { return [pad + "────"] }
                var line = pad + (item.attributedTitle?.string ?? item.title)
                if item.isSectionHeader { line = pad + "[\(item.title)]" }
                if !item.isEnabled { line += "  (disabled)" }
                if item.state == .on { line += "  ✓" }
                if let url = item.toolTip, url.hasPrefix("http") { line += "  → \(url)" }
                return [line] + (item.submenu.map { render($0, depth + 1) } ?? [])
            }
        }
        return render(menu, 0).joined(separator: "\n")
    }

    // MARK: Actions

    @objc func openURL(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String, let url = URL(string: s) else { return }
        NSWorkspace.shared.open(url)
    }

    @objc func copyURL(_ sender: NSMenuItem) {
        guard let s = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
    }

    @objc func openLog(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        if !FileManager.default.fileExists(atPath: path) { FileManager.default.createFile(atPath: path, contents: nil) }
        let console = URL(fileURLWithPath: "/System/Applications/Utilities/Console.app")
        NSWorkspace.shared.open([URL(fileURLWithPath: path)], withApplicationAt: console, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc func reveal(_ sender: NSMenuItem) {
        guard let path = sender.representedObject as? String else { return }
        NSWorkspace.shared.selectFile(nil, inFileViewerRootedAtPath: path)
    }

    @objc func start(_ sender: NSMenuItem) {
        guard let root = sender.representedObject as? String else { return }
        var request = Request(command: .up)
        request.directory = root
        request.hold = true
        request.holderName = "menu bar"
        request.wait = false
        send(request)
    }

    @objc func restart(_ sender: NSMenuItem) {
        guard let root = sender.representedObject as? String else { return }
        var request = Request(command: .restart)
        request.directory = root
        send(request)
    }

    @objc func stop(_ sender: NSMenuItem) {
        guard let root = sender.representedObject as? String else { return }
        var request = Request(command: .down)
        request.target = root
        send(request)
    }

    @objc func stopAll() {
        var request = Request(command: .down)
        request.all = true
        send(request)
    }

    @objc func toggleLogin() {
        if FileManager.default.fileExists(atPath: LaunchAgent.plist.path) {
            // Removing the agent with bootout would stop this daemon too, so only remove the file.
            try? FileManager.default.removeItem(at: LaunchAgent.plist)
        } else {
            let executable = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
                .resolvingSymlinksInPath().path
            do { _ = try LaunchAgent.writePlist(executable: executable, paths: daemon.paths) } catch {
                alert("Could not set Dev Stack to start at login", String(describing: error))
            }
        }
    }

    @objc func quitApp() { quit() }

    func send(_ request: Request) {
        daemon.handle(request) { [weak self] response in
            DispatchQueue.main.async {
                self?.updateButton()
                if !response.ok, request.command != .down {
                    self?.alert("Dev Stack", response.error ?? "Something went wrong.")
                }
            }
        }
    }

    // MARK: Helpers

    func action(_ title: String, _ selector: Selector, key: String = "", object: Any? = nil) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        item.representedObject = object
        return item
    }

    func disabled(_ title: String) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.isEnabled = false
        return item
    }

    func dot(_ state: String) -> NSImage {
        let color: NSColor
        switch state {
        case "running": color = .systemGreen
        case "starting", "waiting", "stopping", "partial": color = .systemYellow
        case "failed", "crashed": color = .systemRed
        default: color = .tertiaryLabelColor
        }
        let size = NSSize(width: 8, height: 8)
        return NSImage(size: size, flipped: false) { rect in
            color.setFill()
            NSBezierPath(ovalIn: rect.insetBy(dx: 0.5, dy: 0.5)).fill()
            return true
        }
    }

    func alert(_ title: String, _ text: String) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = text
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
