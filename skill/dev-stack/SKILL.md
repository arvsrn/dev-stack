---
name: dev-stack
description: Load before starting, stopping or checking a project's dev servers, and before setting a project up to use dev-stack. Use when you need a project running to test or look at it, when asked to "set up dev-stack" for a repo, or when a repo has a dev-stack.toml.
---

# dev-stack

dev-stack runs a project's dev servers for each checkout (the main folder or a git worktree), gives them their own
ports, and stops them once nobody is using them. A daemon owns every process; you talk to it with the `dev-stack`
command. The person sees everything that runs in a menu bar item.

If `dev-stack` isn't found, it isn't installed. Tell the person: clone https://github.com/arvsrn/dev-stack and run
`./scripts/install.sh`.

## Running a project

When the repository has a `dev-stack.toml`:

- `dev-stack up`, from the checkout you're working in. It starts the stack or reuses the running one, waits until every
  port accepts connections, and prints the URLs. Use those URLs; don't guess ports.
- Never start the project's dev servers any other way (`pnpm dev`, `npm run dev`, `next dev`, background shells). They
  would clash with the stack's and keep running after you're gone.
- `dev-stack logs [process]` shows output; add `-n 200` for more. Read it when something fails to start.
- `dev-stack restart` after changing config or dependencies. Code changes usually hot-reload without it.
- `dev-stack ls` shows every stack on the machine, which ones are running, and who holds them.

You hold a lease on the stack from `up` until your session ends. When the last holder is gone it stops by itself, so
you don't need to clean up. Run `dev-stack down` only if you were asked to stop it or must stop it to continue.

If `up` fails, it prints why and where the log is. Fix the cause (a missing dependency, a wrong command in
`dev-stack.toml`) rather than starting servers by hand.

## Setting up a project

When asked to set up dev-stack for a repository, write `dev-stack.toml` at its root, check it works, and tell the
project's agents to use it. Work it out from the repository; ask the person only for what the code can't tell you.

### 1. Find the processes

Read the root `package.json` (or Makefile, Procfile, docker-compose, README) and the dev scripts it calls. List each
long-running process a person starts to work on the app: web client, API server, worker, desktop app. Leave out
watchers that a dev server already runs, and one-off steps (codegen, builds), which go in `setup` instead.

For each process, find from the code:

- **How it picks its port.** Look for `--port`, `PORT`, `process.env.*PORT*`, and hard-coded numbers like `3000`.
  dev-stack hands out the port, so the process must take it from `${port}` in its command or from an environment
  variable. If the dev script hard-codes a port, run the underlying command directly with `--port ${port}` instead of
  the script. A port that can't be configured at all needs a fixed `port = <number>`.
- **How it finds the other processes.** A client usually needs the API's URL (`NEXT_PUBLIC_API_URL`, `VITE_API_URL`,
  `API_URL`); a server often needs the client's origin for CORS or WebSocket checks (`CLIENT_ORIGIN`,
  `ALLOWED_ORIGINS`, `CORS_ORIGIN`). Pass them as `${<process>.url}`. Search for `localhost:` in the source: every hit
  is an address that needs a variable.
- **What it needs first.** A desktop app that loads the web client `needs = ["client"]`.

Run the last command with `exec` (`exec bun run src/index.ts`) so signals reach the server directly.

### 2. Decide main versus worktrees

- **Main checkout:** usually `pinned = true` (stays up) and `follow_git = true` (restarts after a pull). If sign-in
  (OAuth, Supabase, Auth0, Clerk) is set up for `localhost:<port>`, keep it there: `host = "localhost"` and fixed
  ports under `[main]`, for example `process.client.port = 3000`. Otherwise the person can't sign in.
- **Worktrees:** a fresh worktree has no `node_modules`, no git submodules, no build outputs and no untracked `.env`
  files. Put everything it needs in `[worktree] setup`, for example
  `setup = "git submodule update --init && pnpm install --frozen-lockfile --prefer-offline && pnpm --filter shared build"`.
  Look for submodules (`.gitmodules`), workspace packages that must be built before others import them, and code that
  needs secrets from an untracked `.env`. If sign-in can't work on a worktree's host, look for a flag that turns it
  off in development and set it under `[worktree]`.

### 3. Write the file

```toml
name = "myapp"

[process.client]
cwd  = "apps/client"
run  = "exec pnpm exec next dev --port ${port}"
port = "auto"
env  = { NEXT_PUBLIC_API_URL = "${server.url}" }

[process.server]
cwd  = "apps/server"
run  = "exec bun run --hot src/index.ts"
port = "auto"
env  = { PORT = "${port}", CLIENT_ORIGIN = "${client.url}" }

[main]
host       = "localhost"
pinned     = true
follow_git = true
setup      = "pnpm install --frozen-lockfile"
process.client.port = 3000
process.server.port = 4000

[worktree]
idle  = "30s"
setup = "pnpm install --frozen-lockfile --prefer-offline"
```

The first process with a port is what the menu bar's Open opens, so list the one people look at first.

Other keys: `on_exit = "stop-stack"` stops the whole stack when that process exits (a desktop app whose servers
should go with it); `on_exit = "restart"` restarts it; `ready = 300` gives a slow process longer to open its port;
`idle = "never"` keeps an unused stack. Unknown keys are errors, and the message lists the valid ones. The full
reference is in the dev-stack README.

Add `dev-stack.local.toml` to `.gitignore`. It holds the person's own overrides.

### 4. Check it

Test in a worktree, so you don't disturb servers the person is running from the main folder:

```sh
git worktree add ../myapp-dev-stack-check HEAD
cp dev-stack.toml ../myapp-dev-stack-check/
cd ../myapp-dev-stack-check && dev-stack up
```

Then open the printed client URL in a browser and confirm the page loads and its requests reach the other processes'
URLs without errors. Run `dev-stack restart` once and confirm the ports stay the same. Finish with `dev-stack down`
and `git worktree remove --force ../myapp-dev-stack-check`.

Don't bring up the main checkout's stack yourself if the person already runs servers on its fixed ports; tell them to
stop those and run `dev-stack up --hold` in the main folder.

### 5. Tell the project's agents

Add this to the repository's `AGENTS.md` (or `CLAUDE.md`), adjusting the process names:

```md
## Dev servers

Run this project with `dev-stack up` from the repository or worktree you are working in. It prints the URLs to use.
Don't start dev servers any other way. `dev-stack logs [process]` shows their output and `dev-stack ls` shows
everything running. The servers stop by themselves after you exit.
```

Commit `dev-stack.toml`, the `.gitignore` line and the `AGENTS.md` change together.
