import ctypes
from ctypes import wintypes
import io
import json
import os
from pathlib import Path
import shlex
import shutil
import socket
import subprocess
import sys
import tempfile
import threading
import time

import paramiko

from media import iso, qemu_acceleration
from network import Gate, pump
from store import Lock, ProjectHandle, RUNTIME, grant, workspace

RES = Path(getattr(sys, "_MEIPASS", Path(__file__).resolve().parent))
GUEST = RES / "guest-assets" if getattr(sys, "frozen", False) else RES.parent / "Resources/Guest"
DEBIAN = RES / "guest-assets" if getattr(sys, "frozen", False) else RES.parent / "Resources/Debian"
sys.path.insert(0, str(GUEST))
import transfer

HIDDEN = subprocess.CREATE_NO_WINDOW
GIB = 1 << 30


class Job:
    """Keep the VM tied to its owner even if the workbench process terminates."""
    def __init__(self, process):
        native = ctypes.WinDLL("kernel32", use_last_error=True)
        native.CreateJobObjectW.restype = wintypes.HANDLE
        self.handle = native.CreateJobObjectW(None, None)
        self.close_handle = native.CloseHandle
        self.close_handle.argtypes = [wintypes.HANDLE]
        # JOBOBJECT_EXTENDED_LIMIT_INFORMATION on x64. LimitFlags is at offset 16.
        limits = ctypes.create_string_buffer(144)
        ctypes.c_uint32.from_buffer(limits, 16).value = 0x2000
        if not (self.handle and native.SetInformationJobObject(wintypes.HANDLE(self.handle), 9, limits, len(limits))
                and native.AssignProcessToJobObject(wintypes.HANDLE(self.handle), wintypes.HANDLE(process._handle))):
            error = ctypes.WinError(ctypes.get_last_error())
            self.close()
            raise error

    def close(self):
        if self.handle:
            self.close_handle(self.handle)
            self.handle = None


def run(args, **kwargs):
    result = subprocess.run(args, capture_output=True, creationflags=HIDDEN, **kwargs)
    if result.returncode:
        raise RuntimeError(result.stderr.decode(errors="replace").strip() or f"命令退出码 {result.returncode}")
    return result.stdout


class Session:
    def __init__(self, spec, mode, report, save, folder=None, desktop_disk=False, headless=False):
        self.spec, self.mode = spec, mode
        self.report, self.save = report, save
        self.folder = Path(folder) if folder else None
        self.directory = workspace(spec)
        self.disk = self.directory / ("desktop.qcow2" if desktop_disk or mode == "desktop" else "cli.qcow2")
        self.headless = headless
        self.stop_requested = threading.Event()
        self.process = self.transport = self.gate = self.share = self.job = None
        self.qmp_lock = threading.Lock()
        self.monitor = self.monitor_file = None
        self.project_handle = None
        self.desktop_size = None

    def channel(self, command):
        ch = self.transport.open_session(timeout=60)
        ch.exec_command(command)
        return ch

    def command(self, command, timeout=60):
        with self.channel(command) as ch:
            ch.settimeout(timeout)
            out = ch.makefile("rb").read()
            self.status(ch)
            return out

    @staticmethod
    def status(ch):
        status = ch.recv_exit_status()
        if status:
            raise RuntimeError(ch.makefile_stderr("rb").read(8192).decode(errors="replace").strip()
                               or f"客机命令退出码 {status}")

    def qmp(self, obj):
        with self.qmp_lock:
            if not self.monitor or self.process.poll() is not None:
                return
            self.monitor.sendall(json.dumps(obj).encode() + b"\n")
            while line := self.monitor_file.readline():
                reply = json.loads(line)
                if "error" in reply:
                    raise OSError(reply["error"].get("desc", "QEMU 操作失败"))
                if "return" in reply:
                    return reply["return"]
            raise OSError("QEMU 控制通道已断开。")

    def stop(self):
        self.stop_requested.set()
        if self.gate:
            self.gate.revoke()
        if self.transport and not self.transport.is_authenticated():
            self.transport.close()
        try:
            self.qmp({"execute": "system_powerdown"})
        except OSError:
            pass

    def seed(self, stage, config, hostkey, clientkey):
        def content(path):
            return path.read_bytes().replace(b"\r\n", b"\n")
        files = {name: content(RES / name) for name in ("guest.py", "launch.sh", "session.sh", "browser.sh")}
        for name in ("terminal.sh", "project_transfer.py"):
            files[name] = content(GUEST / name)
        if self.mode == "desktop":
            files["check-desktop-exit.py"] = content(DEBIAN / "check-desktop-exit.py")
            files["bound-ip"] = config["bound_ip"].encode("ascii")
            config.update(desktop=True, clipboard=self.spec["shareClipboard"])
            files["desktop-drop.py"] = content(DEBIAN / "desktop-drop.py")
            files["open-claude"] = content(DEBIAN / "open-claude")
            files["tint2rc"] = content(DEBIAN / "tint2rc").replace(
                b"/run/seed/open-claude", b"/run/workbench-panel/open-claude")
            assets = RUNTIME / "desktop-assets"
            files["tint2.deb"] = assets / "tint2.deb"
            for entry in assets.glob("*.whl"):
                files[entry.name] = entry
            if config["clipboard"]:
                files["xclip.deb"] = assets / "xclip.deb"
                files["guest-clipboard.py"] = content(RES / "guest-clipboard.py")
        files["workbench-browser.desktop"] = content(DEBIAN / "workbench-browser.desktop").replace(
            b"/run/seed/workbench-browser", b"/usr/local/bin/workbench-browser")
        buf = io.StringIO()
        hostkey.write_private_key(buf)
        files.update({"hostkey": buf.getvalue().encode(), "authorized_keys": f"{clientkey.get_name()} {clientkey.get_base64()}\n".encode(),
                      "config.json": json.dumps(config).encode()})
        iso(stage / "session.iso", files, "GANK_SESSION")

    def start_vm(self, stage, port):
        qemu = RUNTIME / "qemu"
        if not self.disk.exists():
            tmp = self.directory / (self.disk.stem + ".new")
            self.report("正在创建此工作区的独立系统盘…")
            try:
                run([qemu / "qemu-img.exe", "convert", "-O", "qcow2", RUNTIME / "base.qcow2", tmp])
                tmp.replace(self.disk)
            finally:
                tmp.unlink(missing_ok=True)
        if self.stop_requested.is_set():
            raise InterruptedError("启动已取消。")
        # Keep paths containing QEMU option delimiters out of keyval arguments.
        disk = str(self.disk).replace(",", ",,")
        graphical = self.mode in ("desktop", "claude", "shell") and not self.headless
        args = [qemu / "qemu-system-x86_64.exe", "-L", qemu / "share",
                "-name", "Gank Workbench", "-machine", "q35", *qemu_acceleration(),
                "-cpu", "max", "-smp", str(self.spec["cpus"]), "-m", str(self.spec["memory"]),
                "-nic", "none", "-vga", "virtio", "-display", "sdl,window-close=off" if graphical else "none",
                "-device", "qemu-xhci", "-device", "usb-tablet", "-cdrom", "session.iso",
                "-drive", f"if=virtio,id=workspace,file={disk},format=qcow2,discard=unmap",
                "-chardev", f"socket,id=ctl,host=127.0.0.1,port={port}",
                "-device", "virtio-serial-pci", "-device", "virtserialport,chardev=ctl,name=org.gank.control",
                "-serial", "file:boot.log", "-no-reboot"]
        errlog = self.directory / "runner.log"
        with errlog.open("wb") as log, socket.socket() as control:
            control.bind(("127.0.0.1", 0))
            control.listen(1)
            control.settimeout(.5)
            args += ["-qmp", f"tcp:127.0.0.1:{control.getsockname()[1]}"]
            self.process = subprocess.Popen(args, cwd=stage, stdin=subprocess.DEVNULL, stdout=log,
                                            stderr=log, creationflags=HIDDEN)
            self.job = Job(self.process)
            deadline = time.monotonic() + 30
            while time.monotonic() < deadline:
                try:
                    self.monitor, _ = control.accept()
                    break
                except socket.timeout:
                    if self.process.poll() is not None:
                        raise RuntimeError(errlog.read_text(errors="replace")[-1200:])
            else:
                raise TimeoutError("QEMU 控制通道未就绪。")
            self.monitor.settimeout(5)
            self.monitor_file = self.monitor.makefile("rb")
            if "QMP" not in json.loads(self.monitor_file.readline()):
                raise ValueError("QEMU 控制通道握手失败。")
            self.qmp({"execute": "qmp_capabilities"})

    def share_project(self):
        saved = self.spec["project"]
        self.project_handle = ProjectHandle(saved)
        ch = self.channel("python3 /run/workbench/guest.py share")
        self.share = subprocess.Popen([RUNTIME / "project-share.exe", saved["path"], saved["access"]], stdin=subprocess.PIPE,
                                      stdout=subprocess.PIPE, bufsize=0, creationflags=HIDDEN)
        def incoming():
            try:
                pump(ch.recv, self.share.stdin.write)
            except (OSError, EOFError):
                pass
            finally:
                self.share.stdin.close()
        def outgoing():
            try:
                pump(self.share.stdout.read, ch.sendall)
            except (OSError, EOFError):
                pass
            finally:
                ch.close()
        for target in (incoming, outgoing):
            threading.Thread(target=target, daemon=True).start()
        path = shlex.quote("/mnt/host-project/" + Path(saved["path"]).name)
        self.command(f'for i in $(seq 1 100); do findmnt -rn --mountpoint {path} >/dev/null && exit 0; sleep .2; done; exit 1')

    def copy_project(self):
        with self.channel(f"python3 /run/workbench/guest.py {self.mode}") as ch:
            if self.mode == "import":
                stream = ch.makefile("wb", 65536)
                transfer.send(stream, self.folder)
                stream.flush()
                ch.shutdown_write()
                self.status(ch)
                self.report("项目副本已导入。")
            else:
                destination = transfer.receive(ch.makefile("rb", 65536), self.folder, lambda: self.status(ch))
                self.report(f"已导出到 {destination}")

    def grow(self):
        info = self.command("stat -f -c '%a %S %d' /; findmnt -n -o SOURCE /; blockdev --getsize64 /dev/vda").decode().splitlines()
        free, size, inodes = map(int, info[0].split())
        if free * size >= 1.5 * GIB and inodes >= 32768:
            return
        if shutil.disk_usage(self.directory).free < 4 * GIB:
            self.report("Windows 卷空间不足，系统盘暂缓扩容。")
            return
        if not info[1].startswith("/dev/vda") or not info[1][8:].isdigit():
            raise ValueError("无法识别客机根分区。")
        number = info[1][8:]
        self.qmp({"execute": "block_resize", "arguments": {"device": "workspace", "size": int(info[2]) + 2 * GIB}})
        self.command(f"udevadm settle; growpart /dev/vda {number} && resize2fs /dev/vda{number}")
        self.report("已为系统盘增加 2 GiB。")

    def interact(self, online):
        mode = self.mode
        with self.channel(f"bash /run/workbench/launch.sh {mode} {'online' if online else 'offline'}") as ch:
            ch.shutdown_write()
            self.report("正在打开 Debian 桌面…" if mode == "desktop" else "正在打开 Linux 终端…")
            check = time.monotonic() + 15
            deadline = time.monotonic() + 360
            ready = False
            diagnostics = bytearray()
            while self.transport.is_active() and self.process.poll() is None:
                for available, recv in ((ch.recv_ready, ch.recv), (ch.recv_stderr_ready, ch.recv_stderr)):
                    while available():
                        diagnostics.extend(recv(8192))
                        del diagnostics[:-8192]
                if ch.exit_status_ready():
                    if ch.recv_exit_status() and not self.stop_requested.is_set():
                        raise RuntimeError(diagnostics.decode(errors="replace")[-1500:] or "客机界面启动失败。")
                    return
                if self.stop_requested.wait(.4):
                    return
                if not ready and time.monotonic() >= deadline:
                    raise RuntimeError("等待客机应用窗口超时。\n" + diagnostics.decode(errors="replace")[-1200:])
                if time.monotonic() >= check:
                    if not ready:
                        match = "com.anthropic.Claude" if mode == "desktop" else "XTerm"
                        output = self.command("DISPLAY=:0 xlsclients -l 2>/dev/null || true; "
                                              "for w in $(DISPLAY=:0 xprop -root _NET_CLIENT_LIST 2>/dev/null | grep -oE '0x[0-9a-fA-F]+'); "
                                              "do DISPLAY=:0 xprop -id \"$w\" WM_CLASS; done")
                        if match.encode() in output:
                            ready = True
                            if mode == "desktop":
                                dimensions = self.command("DISPLAY=:0 xdpyinfo | awk '/dimensions:/ {print $2; exit}'")
                                self.desktop_size = tuple(map(int, dimensions.strip().split(b"x")))
                            self.report("Claude 桌面版已就绪。" if mode == "desktop" else "Linux 终端已就绪。")
                    try:
                        self.grow()
                    except (OSError, RuntimeError, ValueError) as error:
                        self.report(f"系统盘扩容检查暂未完成：{error}")
                    check = time.monotonic() + (45 if ready else 8)

    def execute(self):
        with tempfile.TemporaryDirectory(dir=self.directory, prefix="session-") as tmp, socket.socket() as listener:
            stage = Path(tmp)
            hostkey, clientkey = paramiko.RSAKey.generate(2048), paramiko.RSAKey.generate(2048)
            config = dict(hostname=self.spec["hostname"], zone="UTC")
            share = self.mode == "desktop" and self.spec.get("project")
            if share:
                if grant(share["path"], share["access"]) != share:
                    raise ValueError("请重新授权项目目录。")
                config["project"] = Path(share["path"]).name
                config["project_access"] = share["access"]
            online = self.mode in ("desktop", "shell", "claude") and self.spec["proxy"]
            if self.mode == "desktop" and not online:
                raise ValueError("请先配置 HTTP 代理，然后打开桌面版。")
            if online:
                self.report("正在验证代理出口…")
                desktop = self.mode == "desktop"
                rule = self.spec.get("desktopRule", {}) if desktop else self.spec["rules"].setdefault(online, {"scope": "country"})
                if desktop:
                    if rule.get("scope") != "fixed" or not (rule.get("anchor") or {}).get("ip"):
                        raise ValueError("请先在工作台检测并确认绑定桌面出口 IP。")
                    config["bound_ip"] = rule["anchor"]["ip"]
                self.gate = Gate(RUNTIME / "exit-policy.exe", online, rule, self.report, desktop=desktop)
                self.gate.start()
                self.save()
                config["zone"] = self.gate.zone
            self.seed(stage, config, hostkey, clientkey)
            listener.bind(("127.0.0.1", 0))
            listener.listen(1)
            listener.settimeout(1)
            try:
                self.start_vm(stage, listener.getsockname()[1])
                self.report("正在启动 Debian，首次软件模拟启动可能需要数分钟…")
                deadline = time.monotonic() + 300
                while time.monotonic() < deadline and not self.stop_requested.is_set():
                    try:
                        conn, _ = listener.accept()
                        break
                    except socket.timeout:
                        if self.process.poll() is not None:
                            raise RuntimeError((self.directory / "runner.log").read_text(errors="replace")[-1000:])
                else:
                    raise TimeoutError("等待虚拟机连接超时或已取消。")
                self.transport = paramiko.Transport(conn)
                self.transport.banner_timeout = 290
                self.transport.start_client(timeout=300)
                if self.transport.get_remote_server_key() != hostkey:
                    raise ValueError("客机身份验证失败。")
                self.transport.auth_publickey("root", clientkey)
                self.command("python3 /run/workbench/guest.py setup")
                if self.gate:
                    self.transport.request_port_forward("127.0.0.1", 17895, self.gate.forward)
                    if self.mode == "desktop":
                        def guest_check():
                            result = self.command("bash /run/workbench/launch.sh check-exit", timeout=25)
                            self.report(result.decode().strip())
                        self.gate.guest_check = guest_check
                    self.gate.check()
                if share:
                    self.share_project()
                if self.mode in ("import", "export"):
                    if self.mode == "import":
                        self.grow()
                    self.copy_project()
                else:
                    self.interact(bool(online))
            finally:
                if self.gate:
                    self.gate.close()
                    self.gate = None
                if self.transport and self.transport.is_authenticated():
                    try:
                        self.channel("systemctl --no-block poweroff").close()
                    except Exception:
                        pass
                if self.process and self.process.poll() is None:
                    self.stop()
                    try:
                        self.process.wait(75)
                    except subprocess.TimeoutExpired:
                        self.process.kill()
                        self.process.wait()
                if self.transport:
                    self.transport.close()
                if self.share:
                    self.share.terminate()
                    self.share.wait()
                if self.project_handle:
                    self.project_handle.close()
                if self.job:
                    self.job.close()
                if self.monitor_file:
                    self.monitor_file.close()
                if self.monitor:
                    self.monitor.close()
                if (stage / "boot.log").exists():
                    os.replace(stage / "boot.log", self.directory / "boot.log")

    def run(self):
        lock = Lock(self.directory / "session.lock")
        original_report = self.report
        log_lock = threading.Lock()
        try:
            with (self.directory / "session.log").open("w", encoding="utf-8") as log:
                def report(message):
                    with log_lock:
                        if not log.closed:
                            log.write(time.strftime("%H:%M:%S ") + message + "\n")
                            log.flush()
                    original_report(message)
                self.report = report
                try:
                    self.execute()
                    if self.mode in ("desktop", "claude", "shell"):
                        report("沙盒已停止。")
                except Exception as error:
                    report(str(error))
                    raise
        finally:
            self.report = original_report
            if self.gate:
                self.gate.close()
            lock.close()
