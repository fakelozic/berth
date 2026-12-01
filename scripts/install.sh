#!/bin/sh
# Builds berth and installs it for this user: ~/.local/bin/berth and its man page.
set -eu
cd "$(dirname "$0")/.."
zig build -Doptimize=safe
mkdir -p "$HOME/.local/bin" "$HOME/.local/share/man/man1"
install -m 755 zig-out/bin/berth "$HOME/.local/bin/berth"
install -m 644 docs/berth.1 "$HOME/.local/share/man/man1/berth.1"
echo "Installed $HOME/.local/bin/berth and man berth"
