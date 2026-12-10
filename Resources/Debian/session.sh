#!/bin/sh
# Trusted PID 1 from the read-only application seed.
set -eu
export PATH=/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin
export LANG=C.UTF-8 LC_ALL=C.UTF-8 HOME=/root
exec </dev/hvc0 >/dev/hvc0 2>&1
chmod 0600 /dev/hvc1
shutdown_guest() {
  result=$?
  trap - EXIT HUP TERM INT
  if [ "$result" -ne 0 ]; then
    echo "[workbench] Debian session failed (status $result)."
    printf 'DESKTOP_FAILED\n' >/dev/hvc1
  fi
  kill -TERM -1 2>/dev/null || true
  sleep .3
  kill -KILL -1 2>/dev/null || true
  sync
  mount -o remount,ro / 2>/dev/null || true
  /bin/busybox poweroff -f
}
trap shutdown_guest EXIT
trap 'exit 0' TERM HUP INT
desktop_error() {
  printf '[workbench:error] %s\n' "$*" >&2
  exit 1
}
(while [ ! -f /run/hostctl/poweroff ]; do sleep 1; done; kill -TERM 1) &
mode= host=workbench zone=UTC online= shared_project= clipboard=
for arg in $(cat /proc/cmdline); do
  case "$arg" in
    sandbox.mode=*) mode=${arg#*=} ;;
    sandbox.hostname=*) host=${arg#*=} ;;
    sandbox.timezone=*) zone=${arg#*=} ;;
    sandbox.project=ro) shared_project=ro ;;
    sandbox.project=rw) shared_project=rw ;;
    sandbox.project=*) desktop_error '项目共享模式无效，请更新工作台。' ;;
    sandbox.clipboard=1) clipboard=1 ;;
    sandbox.proxy=17895) online=1 ;;
  esac
done
case "$mode" in desktop|import|export) ;; *) exit 1 ;; esac
if [ "$mode" = desktop ] && [ -z "$online" ]; then
  desktop_error 'Debian 桌面需要配置代理，Claude 未启动。'
fi
case "$mode" in
  desktop) python3 /run/seed/desktop-storage.py & ;;
  import) python3 /run/seed/desktop-storage.py --once ;;
esac
case "$host" in ''|*[!a-zA-Z0-9.-]*) exit 1 ;; esac
case "$zone" in ''|/*|*..*|*[!a-zA-Z0-9_+./-]*) exit 1 ;; esac
[ -f "/usr/share/zoneinfo/$zone" ]
ln -snf "/usr/share/zoneinfo/$zone" /etc/localtime
export TZ="$zone"
hostname "$host"
if ! id sandbox >/dev/null 2>&1; then useradd -m -s /bin/bash sandbox; fi
uid=$(id -u sandbox)
gid=$(id -g sandbox)
sandbox_home=/home/sandbox
runtime_dir=/run/user/$uid
as_user() {
  setpriv --reuid="$uid" --regid="$gid" --init-groups -- env HOME="$sandbox_home" \
    USER=sandbox LOGNAME=sandbox XDG_RUNTIME_DIR="$runtime_dir" "$@"
}
as_user mkdir -p "$sandbox_home/workspace"
selection=/var/lib/workbench-project
mkdir -p "$selection"
project="$sandbox_home/workspace"
if [ -f "$selection/current" ]; then
  current=$(cat "$selection/current")
  case "$current" in ''|*[!0-9a-f]*) exit 1 ;; esac
  [ "${#current}" = 32 ] || exit 1
  project="$sandbox_home/workspace-imports/$current"
fi
case "$mode" in
  import)
    imported=$(as_user python3 /run/seed/project_transfer.py import "$sandbox_home/workspace-imports" < /dev/vdb)
    case "$imported" in ''|*[!0-9a-f]*) exit 1 ;; esac
    [ "${#imported}" = 32 ] && [ ! -f /run/hostctl/poweroff ]
    printf '%s\n' "$imported" > "$selection/current.tmp"
    mv "$selection/current.tmp" "$selection/current"
    ;;
  export)
    as_user python3 /run/seed/project_transfer.py export "$project" > /dev/vdb
    ;;
esac
if [ "$mode" != desktop ]; then sync; printf 'TRANSFER_OK\n' > /dev/hvc1; exit 0; fi
printf 'DESKTOP_DISPLAY\n' >/dev/hvc1
share_root=/mnt/host-project
read_project_name() {
  # The sentinel preserves trailing newlines in legal filenames.
  name_with_marker=$(cat "$1" && printf .) || desktop_error '无法读取共享文件夹原名，请重新选择。'
  project_name=${name_with_marker%.}
  case "$project_name" in ''|.|..|*/*) desktop_error '共享文件夹原名无效，请重新选择。' ;; esac
}
remove_home_link() {
  # The user may have replaced or moved a previously generated shortcut.
  if [ -L "$1" ] && [ "$(readlink -n -- "$1" && printf .)" = "$2." ]; then
    as_user rm -- "$1"
  fi
}
if [ -f "$selection/home-name" ]; then
  read_project_name "$selection/home-name"
  remove_home_link "$sandbox_home/$project_name" "$share_root/$project_name"
  rm "$selection/home-name"
fi
# Old bookmarks at this path must keep pointing to the sandbox's local project.
ln -snfT "$project" "$selection/active"
# A fresh, root-owned /run provides a stable shortcut even if a host share has the same name.
ln -sT "$project" "/run/工作副本"
if [ -n "$shared_project" ]; then
  read_project_name /run/hostctl/project-name
  project="$share_root/$project_name"
  mkdir -p "$share_root"
  mount -t tmpfs -o mode=0755,nosuid,nodev tmpfs "$share_root"
  mkdir -- "$project" || desktop_error 'Debian 无法使用所选文件夹原名创建挂载目录。'
  mount -t virtiofs -o "$shared_project,nodev,nosuid" project "$project" ||
    desktop_error '无法挂载授权的项目目录。请确认文件夹仍可访问，再打开 Claude。'
  # VirtioFS can present host-owned files as UID 0. Trust only the project the
  # user granted, for this session, without writing to either Git config file.
  export GIT_CONFIG_COUNT=1 GIT_CONFIG_KEY_0=safe.directory GIT_CONFIG_VALUE_0="$project"
  remove_home_link "$sandbox_home/项目" "$selection/active"
  case "$project_name" in
    .*|workspace|workspace-imports) ;; # Keep guest configuration and local storage private.
    *)
      shortcut="$sandbox_home/$project_name"
      if [ ! -e "$shortcut" ] && [ ! -L "$shortcut" ]; then
        cp /run/hostctl/project-name "$selection/home-name.tmp"
        mv -fT "$selection/home-name.tmp" "$selection/home-name"
        as_user ln -sT -- "$project" "$shortcut"
      fi
      ;;
  esac
elif [ ! -e "$sandbox_home/项目" ] && [ ! -L "$sandbox_home/项目" ]; then
  as_user ln -sT -- "$selection/active" "$sandbox_home/项目"
fi

mkdir -p /dev/pts /dev/shm /tmp /run/dbus
mount -t devpts -o mode=0620,gid=5 devpts /dev/pts
mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /dev/shm
mount -t tmpfs -o mode=1777,nosuid,nodev tmpfs /tmp
install -d -m 1777 /tmp/.X11-unix
dpkg-deb -x /run/seed/tint2.deb /run/workbench-panel
install -Dm0644 /run/seed/workbench-browser.desktop /usr/local/share/applications/workbench-browser.desktop
install -d -m 0755 /etc/xdg/xdg-desktop-portal
printf '[preferred]\ndefault=gtk\n' > /etc/xdg/xdg-desktop-portal/openbox-portals.conf
install -d -o "$uid" -g "$gid" -m 0700 "$runtime_dir"
if [ ! -s /etc/machine-id ]; then dbus-uuidgen > /etc/machine-id; fi
/usr/lib/systemd/systemd-udevd --daemon
udevadm trigger --type=subsystems --action=add
udevadm trigger --type=devices --action=add
udevadm settle --timeout=20
if [ -n "$clipboard" ]; then
  # Openbox here is a single, non-logind session. Both the daemon and agent
  # run as the desktop user; this port carries clipboard data, never mouse input.
  port=/dev/virtio-ports/com.redhat.spice.0
  [ -c "$port" ] || desktop_error '未找到剪贴板设备，请关闭该工作区的剪贴板共享后重试。'
  chmod 0600 "$port"
  # The Mac runner publishes this only after applying the window's initial
  # focus to the live port. Only then may the guest user open the device.
  i=0
  until [ -f /run/hostctl/clipboard-ready ]; do
    [ "$i" -lt 100 ] || desktop_error 'Mac 未能就绪剪贴板通道。请重新打开工作区。'
    i=$((i + 1)); sleep .1
  done
  chown "$uid:$gid" "$port"
  dpkg-deb -x /run/seed/spice-vdagent.deb /run/workbench-spice
  export WORKBENCH_SPICE=/run/workbench-spice/usr
fi
dbus-daemon --system --fork
ip link set lo up
for link in /sys/class/net/*; do
  [ "${link##*/}" = lo ] || { echo '[workbench] Unexpected network interface'; exit 1; }
done
[ -z "$(ip -4 route show default)" ] && [ -z "$(ip -6 route show default)" ] || exit 1
if [ -n "$online" ]; then
  as_user python3 /run/seed/workbench-proxy &
  relay=$!
  i=0
  until ss -H -ltn 'sport = :17895' | grep -q '127.0.0.1:17895'; do
    kill -0 "$relay" && [ "$i" -lt 50 ] || exit 1
    i=$((i + 1)); sleep .1
  done
  export https_proxy=http://127.0.0.1:17895 http_proxy=http://127.0.0.1:17895
  export HTTPS_PROXY="$https_proxy" HTTP_PROXY="$http_proxy"
  export no_proxy=localhost,127.0.0.1,::1 NO_PROXY=localhost,127.0.0.1,::1
  printf 'NETWORK_READY\n' >/dev/hvc1
fi

printf 'DESKTOP_PROXY_CHECK\n' >/dev/hvc1
if [ ! -r /run/hostctl/expected-ip ]; then
  desktop_error '缺少工作区绑定 IP，请先在工作台检查并绑定出口。'
fi
# Open the host's read-only binding as PID 1. The probe itself runs as the
# desktop user, in Python isolated mode, through the same loopback proxy.
check_exit() {
  if as_user python3 -I /run/seed/check-desktop-exit.py </run/hostctl/expected-ip 2>/run/desktop-exit-error; then
    printf 'EXIT_OK %s\n' "$1" >/dev/hvc1
  else
    printf 'EXIT_FAILED %s\n' "$1" >/dev/hvc1
    return 1
  fi
}
exit_request() {
  cat /run/hostctl/exit-check 2>/dev/null || true
}
last_request=
i=0
while :; do
  request=$(exit_request)
  if [ -n "$request" ] && [ "$request" != "$last_request" ]; then
    last_request=$request
    if ! check_exit "$request"; then
      reason=$(cat /run/desktop-exit-error)
      desktop_error "${reason:-Debian 出口验证失败，Claude 未启动。}"
    fi
  fi
  if [ -n "$request" ] && [ "$request" = "$(cat /run/hostctl/exit-accepted 2>/dev/null || true)" ]; then break; fi
  i=$((i + 1))
  [ "$i" -lt 180 ] || desktop_error '未收到有效的联网许可，请检查代理后重试。'
  sleep .5
done
# The authenticated lifecycle port is root-only. Each recovery attempt has its
# own host-issued token, so a previous result cannot reopen a suspended session.
(
  while :; do
    request=$(exit_request)
    if [ -n "$request" ] && [ "$request" != "$last_request" ]; then
      last_request=$request
      check_exit "$request" >/dev/null || true
    fi
    sleep 1
  done
) &

export DISPLAY=:0 XAUTHORITY=/run/workbench.xauth XDG_SESSION_TYPE=x11 XDG_CURRENT_DESKTOP=Openbox
touch "$XAUTHORITY"
xauth -f "$XAUTHORITY" add "$DISPLAY" . "$(mcookie)"
chgrp "$gid" "$XAUTHORITY"
chmod 0640 "$XAUTHORITY"
setsid -c /usr/lib/xorg/Xorg "$DISPLAY" vt1 -keeptty -noreset -nolisten tcp \
  -auth "$XAUTHORITY" -config /run/seed/xorg.conf </dev/tty1 &
xorg=$!
i=0
until xdpyinfo >/dev/null 2>&1; do
  kill -0 "$xorg" && [ "$i" -lt 150 ] || { echo '[workbench] X11 failed to start'; exit 1; }
  i=$((i + 1)); sleep .2
done
printf 'DESKTOP_CLIENT\n' >/dev/hvc1
if [ -d /run/hostctl/drops ]; then
  mkdir /run/workbench-drops /run/gank-inbox
  mount --bind /run/hostctl/drops /run/workbench-drops
  mount -t tmpfs -o "size=512M,mode=0700,uid=$uid,gid=$gid,nodev,nosuid,noexec" tmpfs /run/gank-inbox
  # Only create this public shortcut on the fresh mount. Never replace a guest user's file at "latest".
  ln -sT /run/gank-latest-drop /run/gank-inbox/latest
  # Only the privileged relay writes to the VM lifecycle port. The X11 helper is an ordinary guest user.
  (as_user python3 /run/seed/desktop-drop.py | while read -r batch result extra; do
    case "$result" in ACCEPTED|SAVED|FAILED) ;; *) continue ;; esac
    case "$batch" in ''|*[!0-9a-f-]*) continue ;; esac
    if [ "${#batch}" = 36 ] && [ -z "$extra" ]; then
      if [ "$result" != FAILED ]; then
        # Both selector paths are in root-owned /run, outside the writable inbox.
        ln -sT "/run/gank-inbox/$batch" /run/gank-latest-drop.next
        mv -fT /run/gank-latest-drop.next /run/gank-latest-drop
      fi
      printf 'DROP %s %s\n' "$batch" "$result" >/dev/hvc1
    fi
  done) &
fi
as_user dbus-run-session -- /bin/sh /run/seed/desktop-session.sh &
desktop=$!
i=0
visible_claude_window() {
  for window in $(xprop -root _NET_CLIENT_LIST | grep -oE '0x[0-9a-fA-F]+'); do
    if xprop -id "$window" WM_CLASS 2>/dev/null |
       grep -Fxq 'WM_CLASS(STRING) = "com.anthropic.claude", "com.anthropic.Claude"' &&
       xwininfo -id "$window" 2>/dev/null | grep -q 'Map State: IsViewable'; then return 0; fi
  done
  return 1
}
until visible_claude_window; do
  kill -0 "$xorg" && kill -0 "$desktop" && [ "$i" -lt 180 ] || {
    echo '[workbench] The Claude Desktop window did not appear.'; exit 1
  }
  i=$((i + 1)); sleep .5
done
echo '[workbench] READY mode=desktop'
printf 'READY\n' >/dev/hvc1
wait "$desktop"
