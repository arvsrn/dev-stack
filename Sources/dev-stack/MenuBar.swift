import AppKit
import DevStackCore

final class MenuBar {
    static let shared = MenuBar()
    func attach(to daemon: Daemon, quit: @escaping () -> Void) {}
}
