# dev-stack

Dev servers for every project and worktree on your Mac, in one menu bar item.

Agents start dev servers all the time, from background shells and from worktrees, and nothing remembers them once the
agent is done. Ports clash, servers pile up, and there's no single place to see what's running or stop it.

dev-stack runs them for you instead:

- **One command.** `dev-stack up` starts this checkout's servers, or reuses them if they're already up, waits until
  they accept connections, and prints their URLs. Agents in any tool can use it, because it's just a shell command.
- **They stop on their own.** Whoever ran `dev-stack up` (an agent, a terminal) holds a lease. When the last holder
  exits, even by crashing, the stack stops 30 seconds later. Nothing is left running that nobody is using.
- **Every worktree gets its own.** Each checkout gets its own ports, kept across restarts, and its own host name:
  `myapp.localhost` for the main folder, `login-fix.myapp.localhost` for a worktree on `login-fix`.
- **Your main checkout follows git.** Pin it and it stays up. Pull, and it restarts on the new code.
- **One place to see it all.** The menu bar item lists every stack of every project, with Open, Restart, Stop and logs.

```
$ dev-stack up
● runic/login-fix is running
  client  http://login-fix.runic.localhost:42004
  server  http://login-fix.runic.localhost:42005
Held by claude (pid 812). It stops once no holder is left.
```

```
$ dev-stack ls
runic
  ● main       running  http://localhost:3000
      pinned · follows git
      ● client    running  :3000
      ● server    running  :4000
  ● login-fix  running  http://login-fix.runic.localhost:42004
      held by claude (pid 812)
      ● client    running  :42004
      ● server    running  :42005
```

macOS only for now.

## Install

Needs Xcode 16 or later (Swift 6).

```sh
git clone https://github.com/arvsrn/dev-stack.git
cd dev-stack
./scripts/install.sh
```

That builds a release binary into `~/.local/bin/dev-stack`, sets the daemon (and its menu bar item) to start at
login, and links the [dev-stack skill](skill/dev-stack/SKILL.md) into Claude Code and OpenCode. Make sure
`~/.local/bin` is on your `PATH`. `dev-stack uninstall` undoes the login item.

## Let your agent set up a project

The skill teaches agents to run projects with dev-stack and to set a project up for it: find its processes and how
they pick ports, write `dev-stack.toml`, check it in a throwaway worktree, and add instructions to `AGENTS.md`. In the
repository, ask:

> Set up dev-stack for this repo.

Other agents can read the skill directly: point them at `skill/dev-stack/SKILL.md` in this repository.

## Set up a project by hand

Run `dev-stack init` at the root of a repository, or write `dev-stack.toml` yourself:

```toml
[process.web]
run  = "pnpm exec next dev --port ${port}"
port = "auto"
env  = { NEXT_PUBLIC_API_URL = "${api.url}" }

[process.api]
run  = "bun run --hot src/index.ts"
cwd  = "apps/api"
port = "auto"
env  = { PORT = "${port}", CLIENT_ORIGIN = "${web.url}" }

[main]                 # the main checkout
pinned     = true      # stays up with nobody using it
follow_git = true      # restarts when HEAD moves

[worktree]             # every git worktree
idle  = "30s"          # stops 30s after the last holder exits
setup = "pnpm install --frozen-lockfile --prefer-offline"
```

Commit it, so every worktree has it. Then tell your agents, for example in `AGENTS.md` or `CLAUDE.md`:

```md
## Dev servers

Run this project with `dev-stack up` from the repository or worktree you are working in. It prints the URLs to use.
Don't start dev servers any other way. `dev-stack logs [process]` shows their output and `dev-stack ls` shows
everything running. The servers stop by themselves after you exit.
```

[examples/runic.toml](examples/runic.toml) is a full config for a Next.js client and Bun server, where the main checkout
keeps `localhost:3000` (where its sign-in is set up) and worktrees run on their own ports without sign-in.

## Config

| Key | Where | Meaning |
| --- | --- | --- |
| `run` | process | Shell command, run with `/bin/sh -c` from the checkout root (or `cwd`). Use `exec` for the last command so signals reach the server directly. |
| `cwd` | process | Directory relative to the checkout root. |
| `port` | process | `"auto"` for a port from 42000–42999 that the checkout keeps, a number for a fixed one, or leave it out. |
| `env` | process | Extra environment. |
| `needs` | process | Processes that must be ready (port open) before this one starts. |
| `on_exit` | process | When it exits: `nothing` (default; the rest keeps running), `stop-stack`, or `restart`. |
| `on_crash` | process | The same, for a non-zero exit. Defaults to `on_exit`. |
| `ready` | process | Seconds to wait for its port to open. Default 120. |
| `name` | top | Project name. Defaults to the main checkout's folder name. |
| `pinned` | top, section | Stay up with no leases. |
| `idle` | top, section | How long an unleased stack waits before stopping: `"30s"`, `"5m"`, or `"never"`. Default `30s`. |
| `follow_git` | top, section | Restart when the checkout's `HEAD` moves. |
| `setup` | top, section | Command to run before starting, such as an install. |
| `host` | top, section | Host name for URLs; may use `${checkout}` and `${project}`. |

`[main]` and `[worktree]` override the top level for that kind of checkout, including any
`process.<name>.<key>`. A `dev-stack.local.toml` next to `dev-stack.toml` overrides both, for personal preferences;
keep it out of git. Worktrees also read the main checkout's local file.

Strings can refer to `${port}`, `${url}` and `${host}` for the process itself, `${<process>.port}` and
`${<process>.url}` for another, and `${project}`, `${checkout}` and `${root}`. Every process also gets `PORT` (if it
has one) and `DEV_STACK_<PROCESS>_PORT` / `DEV_STACK_<PROCESS>_URL` for every process with a port.

### Close the app, stop the servers

To have a desktop app take its servers down when you quit it:

```toml
[process.desktop]
run     = "pnpm --filter desktop dev"
needs   = ["web", "api"]
on_exit = "stop-stack"
```

Or only in worktrees, keeping the main checkout's servers up:

```toml
[main]
process.desktop.on_exit = "nothing"
```

## Commands

| Command | |
| --- | --- |
| `dev-stack up` | Start this checkout's stack or reuse it; take a lease; print the URLs. `--hold` keeps it until `down`; `--holder <pid>` names who holds it; `--no-wait` returns at once. |
| `dev-stack down` | Stop this checkout's stack. `down <project>`, `down <project>/<checkout>` or `down --all` for others. |
| `dev-stack restart` | Stop and start this checkout's stack. |
| `dev-stack ls` | Every stack, every project. `--json` for scripts. |
| `dev-stack logs [process]` | This checkout's logs. `-f` to follow, `-n <lines>`. |
| `dev-stack url [process]`, `open [process]` | Print or open a URL. |
| `dev-stack release` | Drop your lease without stopping anything. |
| `dev-stack init` | Write a starter `dev-stack.toml`. |
| `dev-stack install`, `uninstall` | Start the daemon at login, or stop doing so. |
| `dev-stack quit` | Stop every stack and the daemon. |

## How it works

`dev-stack` is one Swift binary. `dev-stack daemon` is the long-running part: it owns every process it starts and
draws the menu bar item. Every other command talks to it over a Unix socket and starts it if needed.

- **Leases.** `up` walks up from itself past shells and wrappers to the first process that will outlive the command:
  the agent, for an agent's shell tool; the terminal, for a person. The daemon watches that process with kqueue and
  drops its lease the moment it exits.
- **Stopping.** Each process runs in its own process group. Stopping sends `SIGTERM` to the group, waits for every
  process in it to exit, and sends `SIGKILL` after 10 seconds.
- **Crashes.** The daemon records the process groups it runs in `~/.local/state/dev-stack/state.json`. If it dies, the
  next one stops whatever was left and starts the pinned stacks again.

Logs are in `~/.local/state/dev-stack/logs/<project>/<checkout>/`. The design is in [docs/DESIGN.md](docs/DESIGN.md).

## Development

```sh
swift build
swift test
DEV_STACK_HOME=/tmp/ds .build/debug/dev-stack up   # a separate daemon, state and logs
```

## License

MIT
