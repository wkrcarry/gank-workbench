#!/bin/bash
set -eu
if [ "$(id -u)" = 0 ]; then
  exec runuser -u sandbox -- dbus-run-session -- /bin/bash /run/workbench/session.sh
fi
cd "$HOME"
openbox &
gnome-keyring-daemon --start --components=secrets >/dev/null
xdg-mime default workbench-browser.desktop x-scheme-handler/http x-scheme-handler/https text/html
xdg-mime default com.anthropic.Claude.desktop x-scheme-handler/claude
if [ "$WORKBENCH_MODE" = desktop ]; then
  exec claude-desktop --disable-gpu --proxy-server=http://127.0.0.1:17895
fi
exec xterm -u8 -fa monospace -fs 13 -geometry 100x31 -title "Gank · Linux" -e /bin/bash /run/workbench/terminal.sh
