import AppKit
import DevStackCore
import Foundation

enum DaemonMain {
    static var daemon: Daemon!
    static var server: SocketServer!
    static var signalSources: [DispatchSourceSignal] = []

    /// Runs the daemon on the main queue until it is told to quit. Never returns.
    static func run(paths: Paths, menu: Bool) -> Never {
        do { try paths.ensure() } catch { fatal("could not create \(paths.home.path): \(error)") }

        // One daemon per user: the second one to start finds the lock taken and leaves quietly.
        let lock = open(paths.lock.path, O_CREAT | O_RDWR, 0o600)
        guard lock >= 0, flock(lock, LOCK_EX | LOCK_NB) == 0 else {
            print("dev-stack: a daemon is already running.")
            exit(0)
        }

        daemon = Daemon(paths: paths, queue: .main)
        daemon.log("dev-stack \(DevStack.version) daemon started (pid \(getpid()))")
        server = SocketServer(path: paths.socket.path, queue: .main) { request, reply in
            daemon.handle(request, reply: reply)
        }

        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            source.setEventHandler { quit() }
            source.resume()
            signalSources.append(source)
        }
        signal(SIGPIPE, SIG_IGN)

        DispatchQueue.main.async {
            daemon.boot()
            do { try server.start() } catch { fatal(String(describing: error)) }
        }

        if menu {
            let app = NSApplication.shared
            app.setActivationPolicy(.accessory)
            MenuBar.shared.attach(to: daemon, quit: quit)
            app.run()
        }
        dispatchMain()
    }

    static func quit() {
        daemon.log("stopping every stack and quitting")
        server.stop()
        daemon.shutdown { exit(0) }
    }

    static func fatal(_ message: String) -> Never {
        FileHandle.standardError.write(Data("dev-stack daemon: \(message)\n".utf8))
        exit(1)
    }
}
