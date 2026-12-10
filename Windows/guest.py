"""Runs as root from the immutable session CD inside the Windows-hosted VM."""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
from uuid import UUID

MEDIA = Path("/run/workbench")
HOME = Path("/home/sandbox")
ACTIVE = Path("/var/lib/workbench-project")
MOUNT = Path("/mnt/host-project")


def cmd(*args, **kwargs):
    return subprocess.run(args, check=True, **kwargs)


def setup(config):
    if {p.name for p in Path("/sys/class/net").iterdir()} != {"lo"}:
        raise ValueError("发现非回环网卡，已拒绝启动。")
    cmd("ip", "link", "set", "lo", "up")
    zone = config["zone"]
    if not re.fullmatch(r"[A-Za-z0-9_+-]+(?:/[A-Za-z0-9_+-]+)*", zone):
        raise ValueError("无效时区")
    zonefile = Path("/usr/share/zoneinfo") / zone
    if not zonefile.is_file():
        raise ValueError("缺少时区数据")
    cmd("ln", "-snf", zonefile, "/etc/localtime")
    cmd("hostname", config["hostname"])
    ACTIVE.mkdir(exist_ok=True)
    current = ACTIVE / "current"
    project = HOME / "workspace"
    if current.exists():
        ident = current.read_text().strip()
        if not re.fullmatch(r"[0-9a-f]{32}", ident):
            raise ValueError("项目副本记录无效")
        project = HOME / "workspace-imports" / ident
    previous = ACTIVE / "shortcut"
    if previous.exists():
        name, target = json.loads(previous.read_text())
        link = HOME / name
        if link.is_symlink() and os.readlink(link) == target:
            cmd("runuser", "-u", "sandbox", "--", "rm", "--", link)
        previous.unlink()
    name = config.get("project")
    if name:
        if name in (".", "..") or Path(name).name != name:
            raise ValueError("共享目录名称无效")
        project = MOUNT / name
        project.mkdir(parents=True, exist_ok=True)
        cmd("chown", "sandbox:sandbox", project)
        shortcut = None if name.startswith(".") or name in ("workspace", "workspace-imports") else HOME / name
    else:
        shortcut = HOME / "项目"
    if shortcut and not os.path.lexists(shortcut):
        cmd("runuser", "-u", "sandbox", "--", "ln", "-sT", "--", project, shortcut)
        previous.write_text(json.dumps([shortcut.name, str(project)]))
    Path("/run/wb-project").write_text(str(project))
    if config.get("desktop"):
        cmd("dpkg-deb", "-x", MEDIA / "tint2.deb", "/run/workbench-panel")
        cmd("install", "-m", "0755", MEDIA / "open-claude", "/run/workbench-panel/open-claude")
        cmd("install", "-d", "-m", "0755", "/run/workbench-drops", "/run/gank-inbox")
        import pwd
        user = pwd.getpwnam("sandbox")
        cmd("mount", "-t", "tmpfs", "-o", f"size=512M,mode=0700,uid={user.pw_uid},gid={user.pw_gid},nodev,nosuid,noexec",
            "tmpfs", "/run/gank-inbox")
        Path("/run/gank-inbox/latest").symlink_to("/run/gank-latest-drop")
        if config.get("clipboard"):
            with tempfile.TemporaryDirectory(dir="/run") as stage:
                cmd("dpkg-deb", "-x", MEDIA / "xclip.deb", stage)
                cmd("install", "-m", "0755", Path(stage) / "usr/bin/xclip", "/usr/local/lib/workbench/xclip")


def receive_drop():
    src = sys.stdin.buffer
    meta = json.loads(src.readline(32768))
    sizes = meta.pop("sizes")
    if (not isinstance(sizes, list) or not 1 <= len(sizes) <= 16 or len(sizes) != len(meta["names"])
            or any(type(n) is not int or n < 0 for n in sizes) or sum(sizes) > 100 * 1024**2):
        raise ValueError("Invalid drop size")
    batch = meta.pop("id")
    if str(UUID(batch)) != batch:
        raise ValueError("Invalid drop ID")
    with tempfile.TemporaryDirectory(dir="/run/workbench-drops") as stage:
        # The receiver runs as sandbox. Only root can publish or modify its source files.
        root = Path(stage)
        folder = root / batch
        files = folder / "files"
        files.mkdir(parents=True)
        for index, size in enumerate(sizes):
            with (files / str(index)).open("xb") as out:
                while size:
                    chunk = src.read(min(size, 256 * 1024))
                    if not chunk:
                        raise EOFError("Interrupted drop")
                    out.write(chunk)
                    size -= len(chunk)
            (files / str(index)).chmod(0o644)
        action = src.readline(16)
        if action not in (b"attach\n", b"save\n"):
            raise ValueError("Incomplete drop")
        meta["attach"] = action == b"attach\n"
        manifest = folder / "manifest.json"
        manifest.write_text(json.dumps(meta))
        manifest.chmod(0o644)
        for directory in (files, folder, root):
            directory.chmod(0o755)
        result = cmd("runuser", "-u", "sandbox", "--", "env", "DISPLAY=:0", "python3", MEDIA / "guest.py",
                     "deliver-drop", folder, stdout=subprocess.PIPE).stdout.strip()
        if result not in (b"SAVED", b"ACCEPTED"):
            raise ValueError("Drop failed")
        link = Path("/run") / ("gank-latest-" + batch)
        link.symlink_to(Path("/run/gank-inbox") / batch)
        link.replace("/run/gank-latest-drop")
        print(result.decode())


def transfer(mode):
    script = MEDIA / "project_transfer.py"
    if mode == "import":
        ident = cmd("runuser", "-u", "sandbox", "--", "python3", script, mode, HOME / "workspace-imports",
                    stdout=subprocess.PIPE).stdout.decode().strip()
        if not re.fullmatch(r"[0-9a-f]{32}", ident):
            raise ValueError("项目导入未完成")
        tmp = ACTIVE / "current.tmp"
        tmp.write_text(ident)
        tmp.replace(ACTIVE / "current")
    else:
        cmd("runuser", "-u", "sandbox", "--", "python3", script, mode, Path("/run/wb-project").read_text())
    os.sync()


if __name__ == "__main__":
    operation = sys.argv[1]
    config = json.loads((MEDIA / "config.json").read_text())
    if operation == "setup":
        setup(config)
    elif operation == "receive-drop":
        receive_drop()
    elif operation == "deliver-drop":
        import runpy
        bridge = runpy.run_path(str(MEDIA / "desktop-drop.py"))
        print(bridge["deliver"](Path(sys.argv[2])))
    elif operation in ("import", "export"):
        transfer(operation)
    elif operation == "share":
        project = MOUNT / config["project"]
        os.execvp("runuser", ["runuser", "-u", "sandbox", "--", "sshfs", ":/", str(project), "-f",
                              "-o", config.get("project_access", "ro") + ",passive,dir_cache=no,attr_timeout=0,entry_timeout=0,negative_timeout=0,direct_io,nodev,nosuid"])
