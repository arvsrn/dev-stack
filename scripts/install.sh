#!/bin/sh
# Builds dev-stack, installs it to ~/.local/bin (or $PREFIX/bin), and starts its daemon at login.
set -eu
cd "$(dirname "$0")/.."

prefix="${PREFIX:-$HOME/.local}"
bin="$prefix/bin/dev-stack"

swift build -c release --product dev-stack
mkdir -p "$prefix/bin"
install -m 755 .build/release/dev-stack "$bin"
echo "Installed $bin"

case ":$PATH:" in
  *":$prefix/bin:"*) ;;
  *) echo "Add $prefix/bin to your PATH to run dev-stack from anywhere." ;;
esac

# Link the agent skill into Claude Code and OpenCode, where they are installed.
skill="$(pwd)/skill/dev-stack"
for dir in "$HOME/.claude" "$HOME/.config/opencode"; do
  [ -d "$dir" ] || continue
  target="$dir/skills/dev-stack"
  if [ -e "$target" ] && [ ! -L "$target" ]; then
    echo "Left $target alone: it is not a link this script made."
    continue
  fi
  mkdir -p "$dir/skills"
  ln -sfn "$skill" "$target"
  echo "Linked the dev-stack skill at $target"
done

# A daemon from an older build keeps running until it restarts; install restarts it.
"$bin" install
