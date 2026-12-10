#!/bin/sh
# Runs as the project owner, inside a private guest D-Bus session.
set -eu
cd "$HOME"
openbox &
manager=$!
trap 'kill "$manager" 2>/dev/null || true' EXIT
gnome-keyring-daemon --start --components=secrets >/dev/null
if [ -n "${WORKBENCH_SPICE:-}" ]; then
  socket="$XDG_RUNTIME_DIR/spice-vdagent.sock"
  "$WORKBENCH_SPICE/sbin/spice-vdagentd" -x -X -f -u /dev/null -S "$socket" &
  "$WORKBENCH_SPICE/bin/spice-vdagent" -S "$socket" -o 0
fi
xdg-mime default workbench-browser.desktop x-scheme-handler/http x-scheme-handler/https text/html
xdg-mime default com.anthropic.Claude.desktop x-scheme-handler/claude
export BROWSER=/run/seed/workbench-browser
xsetroot -solid '#363839'
/run/seed/open-claude &
# Keep the desktop available even when Claude closes its last window or quits.
/run/workbench-panel/usr/bin/tint2 -c /run/seed/tint2rc
