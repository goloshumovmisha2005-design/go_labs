#!/bin/bash
set -eu
cd "$(dirname "$0")/.."
dir="$HOME/.config/systemd/user"
mkdir -p "$dir"
sed "s|@HOME@|$HOME|g" deployments/systemd/au-guard.service.in > "$dir/au-guard.service"
chmod 0644 "$dir/au-guard.service"
systemd-analyze --user verify "$dir/au-guard.service" || true
echo "unit installed: $dir/au-guard.service"
