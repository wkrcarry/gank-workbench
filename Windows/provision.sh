#!/bin/bash
set -euo pipefail
exec > >(tee -a /var/log/workbench-build.log /dev/ttyS0) 2>&1
trap 'echo WORKBENCH_BUILD_FAILED line=$LINENO; systemctl --no-block poweroff' ERR
export DEBIAN_FRONTEND=noninteractive
mkdir -p /mnt/wbbuild
mount -o ro /dev/sr0 /mnt/wbbuild
if [ -s /mnt/wbbuild/build-proxy ]; then
  proxy=$(cat /mnt/wbbuild/build-proxy)
  export http_proxy="$proxy" https_proxy="$proxy"
fi
sed -i 's,http://deb.debian.org,https://deb.debian.org,g;s,http://security.debian.org,https://security.debian.org,g' /etc/apt/sources.list.d/*.sources
apt-get -o Acquire::Retries=3 update
apt-get install -y --no-install-recommends /mnt/wbbuild/desktop.deb chromium chromium-sandbox openbox xserver-xorg-core xserver-xorg-input-libinput xserver-xorg-video-all xinit xterm xauth x11-utils dbus-x11 gnome-keyring fonts-noto-cjk sshfs openssh-server git curl bash-completion xdg-utils sudo
install -m755 /mnt/wbbuild/claude.bin /usr/local/bin/claude
id sandbox >/dev/null 2>&1 || useradd --create-home --shell /bin/bash sandbox
install -d -m 700 -o sandbox -g sandbox /home/sandbox/workspace
install -d /usr/local/lib/workbench
usermod -p '*' root
cat >/usr/local/lib/workbench/channel <<'EOF'
#!/bin/sh
set -eu
mountpoint -q /run/workbench || mount -o ro,nosuid,nodev /dev/sr0 /run/workbench
port=/dev/virtio-ports/org.gank.control
while [ ! -c "$port" ]; do sleep .2; done
install -m 600 /run/workbench/hostkey /run/workbench-hostkey
mkdir -p /run/sshd
exec 3<>"$port"
exec /usr/sbin/sshd -i -e -f /dev/null -h /run/workbench-hostkey -o AuthorizedKeysFile=/run/workbench/authorized_keys -o PermitRootLogin=prohibit-password -o PasswordAuthentication=no -o KbdInteractiveAuthentication=no -o UsePAM=no -o AllowTcpForwarding=remote -o GatewayPorts=no -o PermitTTY=no <&3 >&3 3>&-
EOF
chmod 755 /usr/local/lib/workbench/channel
cat >/etc/systemd/system/workbench-channel.service <<'EOF'
[Unit]
Description=Workbench private virtio channel
After=systemd-udevd.service local-fs.target
[Service]
RuntimeDirectory=workbench
StandardError=journal+console
ExecStart=/usr/local/lib/workbench/channel
[Install]
WantedBy=multi-user.target
EOF
systemctl enable workbench-channel
systemctl mask ssh.service ssh.socket serial-getty@ttyS0.service getty@tty1.service
touch /etc/cloud/cloud-init.disabled
rm -f /etc/ssh/ssh_host_* /var/lib/systemd/random-seed
rm -rf /var/lib/cloud/instances /var/lib/apt/lists/*
apt-get clean
fstrim / || true
truncate -s 0 /etc/machine-id
sync
echo WORKBENCH_BUILD_OK >/dev/ttyS0
systemctl --no-block poweroff
