#!/bin/sh
set -eu
[ "$#" -eq 1 ]
case "$1" in http://*|https://*) ;; *) exit 1 ;; esac
if [ "${WORKBENCH_MODE:-}" != desktop ]; then
    exec chromium --disable-gpu --user-data-dir="$XDG_RUNTIME_DIR/login-browser" --proxy-server=http://127.0.0.1:17895 -- "$1"
fi
exec chromium --disable-gpu --proxy-server=http://127.0.0.1:17895 -- "$1"
