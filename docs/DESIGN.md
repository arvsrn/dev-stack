# Dev Stack design

Dev Stack runs the dev servers for every project and worktree on a Mac, and stops them when nobody needs them.

## The problem

Agents start dev servers all the time: in background shells, from worktrees, from different tools. Each one picks its own
ports and nothing remembers the process once the agent is done. The result is servers nobody owns, ports that clash, and
no single place to see or stop what is running.

## Words

- **Project**: a git repository with a `dev-stack.toml` at its root. The daemon learns about a project the first time
  `dev-stack up` runs inside it.
- **Checkout**: the main folder of a project, or one of its git worktrees.
- **Stack**: the processes one checkout runs together (for example a client, a server and a desktop app). There is at
  most one stack per checkout.
- **Lease**: a claim on a stack by a running process: an agent session, a terminal, an app. A stack whose leases are all
  gone stops after a grace period.

## Pieces

One binary, `dev-stack`:

- `dev-stack daemon` is the long-running service. It owns every process it starts, and shows the menu bar item. It
  listens on a Unix socket at `~/.local/state/dev-stack/daemon.sock`.
- Every other command is a client of that socket. If the daemon is not running, the command starts it.
- `dev-stack install` adds a LaunchAgent so the daemon starts at login.

The menu bar lives in the daemon's process, so it can never disagree with it.

## Commands

| Command | What it does |
| --- | --- |
| `dev-stack up` | Start this checkout's stack, or reuse it if it is already running. Takes a lease for the caller and prints the URLs. |
| `dev-stack down [--all \| <project>[/<checkout>]]` | Stop a stack. |
| `dev-stack restart` | Stop and start this checkout's stack. |
| `dev-stack ls` | Every stack across every project, with its processes, URLs and lease holders. |
| `dev-stack logs [process] [-f]` | Show a process's output. |
| `dev-stack release` | Drop the caller's lease without stopping anything else. |
| `dev-stack init` | Write a starter `dev-stack.toml`. |
| `dev-stack install` / `uninstall` | Start the daemon at login, or stop doing so. |

## Who holds a lease

`dev-stack up` leases the stack to the nearest ancestor process that is not a shell or wrapper. For an agent that is the
agent itself (its Bash tool spawns a short-lived shell per command); for a person in a terminal it is the terminal app.
`--hold` takes a lease with no holder process: the stack stays until `dev-stack down`. `--holder <pid>` names a holder
explicitly.

The daemon watches every holder with kqueue, so a crashed agent drops its lease as reliably as one that exits cleanly.

## Config

```toml
# dev-stack.toml
name = "runic"                      # optional; defaults to the main checkout's folder name

[process.server]
run  = "pnpm --filter @runic/server dev"
port = "auto"
env  = { PORT = "${port}", RUNIC_CLIENT_URL = "${client.url}" }

[process.client]
run  = "pnpm --filter @runic/client exec next dev --port ${port}"
port = "auto"
env  = { NEXT_PUBLIC_RUNIC_URL = "${server.url}" }

[process.desktop]
run     = "pnpm --filter @runic/desktop dev"
needs   = ["client", "server"]
env     = { RUNIC_RENDERER_URL = "${client.url}" }
on_exit = "stop-stack"

[main]                               # applies to the main checkout only
pinned     = true
follow_git = true
process.desktop.on_exit = "nothing"

[worktree]                           # applies to worktrees only
idle = "30s"
```

A `dev-stack.local.toml` next to it overrides the committed file, key by key. It is for personal preferences and stays
out of git.

### Processes

| Key | Meaning |
| --- | --- |
| `run` | Shell command, run with `/bin/sh -c` from the checkout root (or `cwd`). |
| `cwd` | Directory relative to the checkout root. |
| `port` | `"auto"` for a free port the daemon keeps for this checkout across restarts, a number for a fixed one, or absent. |
| `env` | Extra environment. Values are interpolated. |
| `needs` | Processes that must be ready before this one starts. |
| `on_exit` | `nothing` (default), `stop-stack` or `restart`: what happens when this process exits. |
| `on_crash` | Same values, for a non-zero exit. Defaults to `on_exit`. |
| `ready` | Seconds to wait for the port to accept connections (default 120). |

A process is ready when its port accepts a connection, or as soon as it starts if it has no port.

A process counts as running until every process in its group has exited, not just the one it started. Wrappers like
pnpm exit on `SIGTERM` before the server they started, and a server still holding its port would push the next start
onto a different one.

### Interpolation

`${port}`, `${url}` and `${host}` refer to the process itself; `${<process>.port}` and `${<process>.url}` to another one;
`${project}`, `${checkout}` and `${root}` to the stack. Every process also gets `PORT` (when it has one) and
`DEV_STACK_<PROCESS>_PORT` / `DEV_STACK_<PROCESS>_URL` for every process with a port.

### Addresses

Each checkout has a host name: `<project>.localhost` for the main checkout and `<checkout>.<project>.localhost` for a
worktree, where `<checkout>` is the branch (or folder) name. Browsers send every `*.localhost` name to this machine, so
no setup is needed, and two checkouts never share cookies. URLs are `http://<host>:<port>`.

### Lifecycle

| Key (under `[main]`, `[worktree]` or the root) | Meaning |
| --- | --- |
| `pinned` | The stack stays up with no leases. |
| `idle` | How long an unleased stack waits before stopping. Default `30s`; `"never"` keeps it. |
| `follow_git` | Restart the whole stack when the checkout's `HEAD` changes (a pull, a checkout, a commit). |
| `setup` | A command run before the processes start, such as `pnpm install`. |
| `host` | The host name in URLs, which may use `${checkout}` and `${project}`. A main checkout whose sign-in provider only allows `localhost` can set `host = "localhost"` with fixed ports. |

`[main]` and `[worktree]` can also override any `process.<name>.<key>`.

A process that exits with `on_exit = "nothing"` leaves the rest running; the stack shows as partly running. A process
restarted more than five times in a minute is left stopped.

## Stopping

Every process runs in its own process group. Stopping sends `SIGTERM` to the group, waits up to ten seconds, then sends
`SIGKILL`. When a process's leader exits, the rest of its group is killed too, so nothing it spawned is left behind.

If the daemon itself dies, it records the process groups it owned in `state.json` and kills any survivors when it
starts again, then starts the pinned stacks back up.

## State on disk

```
~/.local/state/dev-stack/
  daemon.sock
  daemon.log
  state.json                 projects, running process groups, pinned stacks, assigned ports
  logs/<project>/<checkout>/<process>.log
```

## Menu bar

The menu bar item runs inside the daemon. It lists stacks grouped by project. Each stack opens to: Open for every
process with a URL, who holds it and when it will stop, Start or Restart and Stop, Copy URL, each process's log in
Console, and Reveal in Finder. At the bottom: Stop All, Start at Login, and Quit. The icon fills, with a count, while
anything runs.

`dev-stack menu-preview` prints the menu as text, for checking it without a screen.

## Not yet

- A reverse proxy so addresses work without a port number.
- Processes that start only on request (a desktop app an agent doesn't need), with `dev-stack up <process>`.
- Windows and Linux.
- Per-checkout data isolation helpers (databases, profiles), which today belong in each project's own scripts.
