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

# A daemon from an older build keeps running until it restarts; install restarts it.
"$bin" install
