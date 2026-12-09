#!/bin/sh
# Runs as the project owner, inside a private guest D-Bus session.
set -eu
cd "$HOME"
openbox &
manager=$!
trap 'kill "$manager" 2>/dev/null || true' EXIT
gnome-keyring-daemon --start --components=secrets >/dev/null
xdg-mime default workbench-browser.desktop x-scheme-handler/http x-scheme-handler/https text/html
xdg-mime default com.anthropic.Claude.desktop x-scheme-handler/claude
export BROWSER=/run/seed/workbench-browser
claude-desktop --disable-gpu --proxy-server=http://127.0.0.1:17895
