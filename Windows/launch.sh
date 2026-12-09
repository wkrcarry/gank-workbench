#!/bin/bash
set -eu
media=/run/workbench
mode="$1"
if [ "$mode" = check-exit ]; then
  exec runuser -u sandbox -- python3 "$media/check-desktop-exit.py" < "$media/bound-ip"
fi
export HOME=/home/sandbox USER=sandbox LOGNAME=sandbox LANG=C.UTF-8 TERM=xterm-256color
export WORKBENCH_DIRECTORY="$(cat /run/wb-project)" WORKBENCH_MODE="$mode"
export DISABLE_AUTOUPDATER=1
export XDG_RUNTIME_DIR=/run/user/$(id -u sandbox) XDG_CURRENT_DESKTOP=Openbox XDG_SESSION_TYPE=x11
install -d -o sandbox -g sandbox -m 0700 "$XDG_RUNTIME_DIR"
if [ "$2" = online ]; then
  export http_proxy=http://127.0.0.1:17895 https_proxy=http://127.0.0.1:17895
  export HTTP_PROXY="$http_proxy" HTTPS_PROXY="$https_proxy"
  export NO_PROXY=localhost,127.0.0.1,::1 no_proxy=localhost,127.0.0.1,::1
fi
export BROWSER=/usr/local/bin/workbench-browser
install -m755 "$media/browser.sh" "$BROWSER"
install -Dm644 "$media/workbench-browser.desktop" /usr/local/share/applications/workbench-browser.desktop
export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$WORKBENCH_DIRECTORY"
# The X server uses the guest VGA and accepts local UNIX socket clients only.
exec xinit /bin/bash "$media/session.sh" -- /usr/lib/xorg/Xorg :0 vt1 -nolisten tcp -noreset
