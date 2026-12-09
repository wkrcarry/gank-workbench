#!/bin/sh
set -eu
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
exec </dev/hvc0 >/dev/hvc0 2>&1
session=
watcher=
relay=
browser_service=
shutdown_guest() {
  trap - EXIT TERM HUP INT
  [ -z "$watcher" ] || kill "$watcher" 2>/dev/null || true
  [ -z "$session" ] || kill -HUP -"$session" 2>/dev/null || true
  [ -z "$browser_service" ] || kill "$browser_service" 2>/dev/null || true
  [ -z "$relay" ] || kill "$relay" 2>/dev/null || true
  sync
  mount -o remount,ro / 2>/dev/null || true
  /bin/busybox poweroff -f
}
trap shutdown_guest EXIT TERM HUP
mount -t devpts devpts /dev/pts 2>/dev/null || { mkdir -p /dev/pts; mount -t devpts devpts /dev/pts; }
mkdir -p /dev/shm
mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /dev/shm
ip link set lo up
mode=shell
host=workbench
zone=UTC
proxy=
for arg in $(cat /proc/cmdline); do
  case "$arg" in
    sandbox.mode=claude|sandbox.mode=import|sandbox.mode=export) mode="${arg#*=}" ;;
    sandbox.hostname=*) host="${arg#*=}" ;;
    sandbox.timezone=*) zone="${arg#*=}" ;;
    sandbox.proxy=17895) proxy=1 ;;
  esac
done
case "$host" in ''|*[!a-zA-Z0-9.-]*) exit 1 ;; esac
case "$zone" in ''|/*|*..*|*[!a-zA-Z0-9_+./-]*) exit 1 ;; esac
hostname "$host"
if [ ! -e /etc/workbench-base-v1 ]; then
  /sbin/apk --force-non-repository --no-network --repositories-file /dev/null add /run/seed/apks/*.apk
  mkdir -p /usr/local/bin
  zstd -dqfc /run/seed/claude.zst > /usr/local/bin/claude.new
  printf '%s  %s\n' 122dd3751257a9e769d8c08b19d16e45f3e86c43a09e18d7182fc01c81143246 /usr/local/bin/claude.new | sha256sum -c -
  chmod 0755 /usr/local/bin/claude.new
  mv /usr/local/bin/claude.new /usr/local/bin/claude
  if ! id sandbox >/dev/null 2>&1; then
    addgroup -g 1000 sandbox
    adduser -D -h /home/sandbox -u 1000 -G sandbox -s /bin/bash sandbox
  fi
  mkdir -p /home/sandbox/workspace
  chown sandbox:sandbox /home/sandbox/workspace
  touch /etc/workbench-base-v1
  sync
fi
id sandbox >/dev/null
[ -f "/usr/share/zoneinfo/$zone" ] || { echo '[workbench] Unknown timezone'; exit 1; }
ln -sf "/usr/share/zoneinfo/$zone" /etc/localtime
export TZ="$zone" LANG=C.UTF-8 TERM=xterm-256color DISABLE_AUTOUPDATER=1
export WORKBENCH_DIRECTORY=/home/sandbox/workspace
selection=/var/lib/workbench-project
if [ -f "$selection/current" ]; then
  current=$(cat "$selection/current")
  case "$current" in ''|*[!0-9a-f]*) exit 1 ;; esac
  [ "${#current}" = 32 ] || exit 1
  WORKBENCH_DIRECTORY="/home/sandbox/workspace-imports/$current"
fi
# Only this PID 1 process writes the root filesystem or decides when it shuts down.
(while [ ! -f /run/hostctl/poweroff ]; do sleep 1; done; kill -TERM 1) &
watcher=$!
case "$mode" in
  import)
    imported=$(su -s /bin/sh sandbox -c 'exec python3 /run/seed/project_transfer.py import /home/sandbox/workspace-imports' < /dev/vdb)
    case "$imported" in ''|*[!0-9a-f]*) exit 1 ;; esac
    [ "${#imported}" = 32 ] || exit 1
    [ ! -f /run/hostctl/poweroff ] || exit 1
    mkdir -p "$selection"
    printf '%s\n' "$imported" > "$selection/current.tmp"
    mv "$selection/current.tmp" "$selection/current"
    ;;
  export)
    su -s /bin/sh sandbox -c 'exec python3 /run/seed/project_transfer.py export "$WORKBENCH_DIRECTORY"' > /dev/vdb
    ;;
esac
case "$mode" in
  import|export)
    sync
    printf 'TRANSFER_OK\n' > /dev/hvc1
    exit 0
    ;;
esac
if [ -n "$proxy" ]; then
  chmod 0600 /dev/hvc1
  cp /run/seed/workbench-proxy /usr/local/bin/workbench-proxy
  chmod 0755 /usr/local/bin/workbench-proxy
  su sandbox -c 'exec /usr/local/bin/workbench-proxy' &
  relay=$!
  export HTTPS_PROXY=http://127.0.0.1:17895 HTTP_PROXY=http://127.0.0.1:17895
  export https_proxy="$HTTPS_PROXY" http_proxy="$HTTP_PROXY" NO_PROXY=localhost,127.0.0.1,::1 no_proxy=localhost,127.0.0.1,::1
fi
# Every browser launch requested by the CLI is handled in the guest.
ln -sf /run/seed/guest-open.py /usr/local/bin/workbench-open
ln -sf /run/seed/guest-open.py /usr/local/bin/xdg-open
export BROWSER=/usr/local/bin/workbench-open
if [ -n "$proxy" ]; then
  if [ ! -e /etc/workbench-chromium-158.0.8127.107-swiftshader ]; then
    echo '[workbench] 正在准备客机授权浏览器…'
    /sbin/apk --no-progress --force-non-repository --no-network --repositories-file /dev/null add /run/seed/browser-apks/*.apk
    touch /etc/workbench-chromium-158.0.8127.107-swiftshader
  fi
  if ! id wb-auth >/dev/null 2>&1; then
    addgroup -S wb-auth
    adduser -S -D -H -G wb-auth -s /sbin/nologin wb-auth
  fi
  mkdir -p /run/workbench-browser
  mount -t tmpfs -o size=192m,mode=0711,nosuid,nodev tmpfs /run/workbench-browser
  chown wb-auth:wb-auth /run/workbench-browser
  chmod 0700 /home/sandbox
  su -s /bin/sh wb-auth -c 'export HOME=/run/workbench-browser; exec /usr/bin/python3 /run/seed/guest_browser.py' &
  browser_service=$!
  # Only loopback is expected. Public DNS and applications use the vsock proxy.
  for link in /sys/class/net/*; do [ "${link##*/}" = lo ] || { echo '[workbench] Unexpected network interface'; exit 1; }; done
  routes=$(ip route show default) || exit 1
  [ -z "$routes" ] && [ -x "$BROWSER" ] && [ -x /usr/bin/chromium-browser ] || exit 1
  printf 'NETWORK_READY\n' > /dev/hvc1
fi
stty sane cols 90 rows 24
export WORKBENCH_MODE="$mode" HOME=/home/sandbox
if [ -c /dev/hvc1 ]; then
  chmod 0600 /dev/hvc1
  (printf "READY\n" > /dev/hvc1) 2>/dev/null || true
fi
echo "[workbench] READY mode=$mode"
setsid sh -c 'exec </dev/hvc0 >/dev/hvc0 2>&1; exec su -s /bin/bash sandbox -c /run/seed/terminal.sh' &
session=$!
wait "$session" || true
