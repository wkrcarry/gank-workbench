import json
import msvcrt
import os
import ctypes
from ctypes import wintypes
from pathlib import Path
import re
import sys
import tempfile
from uuid import UUID, uuid4

from network import endpoint

APP = Path(sys.executable).parent if getattr(sys, "frozen", False) else Path(__file__).resolve().parents[1] / "dist/GankWorkbench"
RUNTIME = APP / "runtime"
DATA = Path(os.environ["LOCALAPPDATA"]) / "GankWorkbench"
SCOPES = {"country": "同一国家或地区", "fixed": "固定 IP", "region": "同一州或省", "city": "同一城市", "any": "不限地区"}


def atomic_json(path, data):
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", prefix=".save-", dir=path.parent, encoding="utf-8", delete=False) as f:
        tmp = Path(f.name)
        try:
            json.dump(data, f, ensure_ascii=False, indent=2)
            f.flush()
            os.fsync(f.fileno())
        except BaseException:
            f.close()
            tmp.unlink(missing_ok=True)
            raise
    try:
        tmp.replace(path)
    finally:
        tmp.unlink(missing_ok=True)


class Lock:
    def __init__(self, path):
        path.parent.mkdir(parents=True, exist_ok=True)
        self.file = path.open("a+b")
        try:
            self.file.seek(0)
            msvcrt.locking(self.file.fileno(), msvcrt.LK_NBLCK, 1)
        except OSError:
            self.file.close()
            raise ValueError("工作台或此工作区已在运行。") from None

    def close(self):
        self.file.close()


def new(name="本地工作区"):
    return dict(id=uuid4().hex, name=name, hostname="workbench", cpus=2, memory=4096,
                proxy="", project=None, rules={}, shareClipboard=True)


def validate(spec):
    if type(spec.setdefault("shareClipboard", True)) is not bool:
        raise ValueError("剪贴板设置无效。")
    if UUID(spec["id"]).hex != spec["id"]:
        raise ValueError("工作区标识无效。")
    if not (0 < len(spec["name"].strip()) <= 80) or not spec["name"].isprintable():
        raise ValueError("请输入 1 至 80 字的工作区名称。")
    if not re.fullmatch(r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?", spec["hostname"]):
        raise ValueError("主机名仅支持小写英文字母、数字及连字符。")
    if not 1 <= spec["cpus"] <= 8 or not 512 <= spec["memory"] <= 8192:
        raise ValueError("CPU 须为 1 至 8 核，内存须为 512 至 8192 MiB。")
    spec["proxy"] = endpoint(spec["proxy"])
    if spec.get("project"):
        if spec["project"].setdefault("access", "ro") not in ("ro", "rw"):
            raise ValueError("共享目录权限无效。")
    if any(rule["scope"] not in SCOPES for rule in spec["rules"].values()):
        raise ValueError("出口规则无效。")


def grant(folder, access="ro"):
    if access not in ("ro", "rw"):
        raise ValueError("共享目录权限无效。")
    path = Path(folder).resolve(strict=True)
    home = Path.home()
    protected = (APP, DATA, home / ".ssh", home / ".gnupg", home / "AppData")
    if (not path.is_dir() or not path.name or path.drive.startswith("\\\\") or home.is_relative_to(path)
            or any(path.is_relative_to(p) or p.is_relative_to(path) for p in protected)
            or len(path.name.encode("utf-8")) > 255):
        raise ValueError("请选择独立的本机项目文件夹，避开工作台、用户配置和凭据目录。")
    stat = path.stat()
    return dict(path=str(path), identity=[stat.st_dev, stat.st_ino], access=access)


def workspace(spec):
    validate(spec)
    return DATA / "workspaces" / spec["id"]


def allocated(path):
    """Windows allocation includes compression and sparse ranges."""
    if not path.exists():
        return 0
    if path.is_dir():
        return sum(allocated(file) for file in path.rglob("*") if file.is_file())
    api = ctypes.WinDLL("kernel32", use_last_error=True)
    api.GetCompressedFileSizeW.restype = wintypes.DWORD
    high = wintypes.DWORD()
    ctypes.set_last_error(0)
    low = api.GetCompressedFileSizeW(str(path), ctypes.byref(high))
    if low == 0xffffffff and ctypes.get_last_error():
        raise ctypes.WinError(ctypes.get_last_error())
    return high.value << 32 | low


class ProjectHandle:
    """Hold the grant's directory open without delete sharing during the session."""
    def __init__(self, saved):
        api = ctypes.WinDLL("kernel32", use_last_error=True)
        api.CreateFileW.restype = wintypes.HANDLE
        self.close_handle = api.CloseHandle
        self.close_handle.argtypes = [wintypes.HANDLE]
        self.handle = api.CreateFileW(saved["path"], 0x80, 3, None, 3, 0x02000000, None)
        if self.handle == ctypes.c_void_p(-1).value:
            raise ctypes.WinError(ctypes.get_last_error())
        try:
            if grant(saved["path"], saved.get("access", "ro")) != saved:
                raise ValueError("共享目录已移动或被替换，请重新授权。")
        except BaseException:
            self.close()
            raise

    def close(self):
        if self.handle:
            self.close_handle(self.handle)
            self.handle = None


def load():
    file = DATA / "workspaces.json"
    if not file.exists():
        items = [new()]
        atomic_json(file, items)
        return items
    items = json.loads(file.read_text(encoding="utf-8"))
    for item in items:
        validate(item)
    if len({s["id"] for s in items}) != len(items):
        raise ValueError("工作区清单含重复标识。")
    return items
