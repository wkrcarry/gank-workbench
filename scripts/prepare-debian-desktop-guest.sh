#!/bin/sh
# Build-only Alpine PID 1. The first 6 GiB of the disposable disk hold ext4,
# its remaining 2 GiB transport the archive back to macOS without mounting it.
set -eu
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C
trap 'echo "BUILD-FAILED (Debian image)" >/dev/console; sync; poweroff -f; sleep 3600' EXIT
mount --make-rprivate / 2>/dev/null || true
root=/debian
seed=/run/seed
mkdir -p "$root"
tar -xzf "$seed/base.tgz" -C "$root"
mkdir -p "$root/workbench-mirror" "$root/proc" "$root/sys" "$root/dev"
mount --bind "$seed/mirror" "$root/workbench-mirror"
for fs in proc sys dev; do mount --bind "/$fs" "$root/$fs"; done
mkdir -p "$root/dev/pts"
mount -t devpts devpts "$root/dev/pts"
mkdir -p "$root/etc/apt/sources.list.d" "$root/etc/apt/apt.conf.d"
mv "$root/etc/apt/sources.list.d/debian.sources" "$root/etc/debian.sources.saved"
cp "$seed/claude-key.asc" "$root/usr/share/keyrings/claude-desktop-archive-keyring.asc"
# These build-only immutable snapshots have pinned metadata and remain subject to apt signature checks.
cat > "$root/etc/apt/sources.list" <<'SOURCES'
deb [check-valid-until=no signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] file:/workbench-mirror/debian trixie main
deb [check-valid-until=no signed-by=/usr/share/keyrings/debian-archive-keyring.gpg] file:/workbench-mirror/debian-security trixie-security main
deb [check-valid-until=no signed-by=/usr/share/keyrings/claude-desktop-archive-keyring.asc] file:/workbench-mirror/anthropic stable main
SOURCES
printf 'Acquire::By-Hash "false";\nAcquire::Languages "none";\nAPT::Get::List-Cleanup "false";\n' > "$root/etc/apt/apt.conf.d/90workbench-build"
printf '#!/bin/sh\nexit 101\n' > "$root/usr/sbin/policy-rc.d"
chmod 0755 "$root/usr/sbin/policy-rc.d"
export DEBIAN_FRONTEND=noninteractive
chroot "$root" apt-get update --error-on=any
packages='libglib2.0-bin xdg-desktop-portal-gtk xserver-xorg-core xserver-xorg-input-libinput x11-xserver-utils x11-utils xinit xauth openbox udev dbus-x11 libpam-systemd iproute2 util-linux procps python3 tzdata chromium chromium-sandbox gnome-keyring fonts-dejavu-core fonts-wqy-microhei ca-certificates busybox-static libasound2t64 libgl1-mesa-dri bubblewrap socat openssh-client git'
set -- $packages "claude-desktop=$(cat "$seed/desktop-version")"
chroot "$root" apt-get --no-install-recommends --yes --print-uris install "$@" > /packages.plan
echo 'BUILD-PACKAGES-BEGIN'
grep "^'file:" /packages.plan || { tail -30 /packages.plan; exit 1; }
echo 'BUILD-PACKAGES-END'
while [ ! -f "$seed/packages-ready" ]; do sleep 1; done
# apt's unprivileged file method cannot open all files on a Mac virtiofs
# share. Stage the signed archive set on ext4 so _apt keeps its normal identity.
umount "$root/workbench-mirror"
cp -R "$seed/mirror/." "$root/workbench-mirror/"
chmod -R a+rX "$root/workbench-mirror"
chroot "$root" apt-get -y --no-install-recommends install "$@"
chroot "$root" dpkg --audit > /audit
[ ! -s /audit ] || { cat /audit; exit 1; }
chroot "$root" sh -ec 'command -v claude-desktop; command -v chromium; command -v openbox; command -v Xorg; command -v gnome-keyring-daemon'
chroot "$root" dpkg-query -W '-f=${binary:Package} ${Version}\n' > "$root/usr/share/workbench-desktop-packages.txt"
rm -f "$root/etc/apt/sources.list" "$root/etc/apt/apt.conf.d/90workbench-build" "$root/usr/sbin/policy-rc.d"
mv "$root/etc/debian.sources.saved" "$root/etc/apt/sources.list.d/debian.sources"
chroot "$root" apt-get clean
rm -rf "$root/var/lib/apt/lists"/* "$root/var/cache/apt/archives"/*.deb "$root/var/log/apt"/*
: > "$root/etc/machine-id"
rm -f "$root/var/lib/dbus/machine-id" "$root/var/lib/systemd/random-seed"
# Ensure directory symlinks from merged-/usr retain their numeric Linux owners.
for fs in dev/pts dev sys proc; do umount "$root/$fs"; done
rm -rf "$root/workbench-mirror"
tar -czf /desktop.tgz -C "$root" .
size=$(wc -c < /desktop.tgz)
[ "$size" -gt 0 ] && [ "$size" -lt 2147483648 ]
dd if=/desktop.tgz of=/dev/vda bs=1M seek=6144 conv=notrunc 2>/dev/null
sync
digest=$(sha256sum /desktop.tgz)
printf 'BUILD-ARCHIVE %s %s\n' "$size" "${digest%% *}"
printf 'READY\n' > /dev/hvc1
trap - EXIT
poweroff -f
sleep 3600
