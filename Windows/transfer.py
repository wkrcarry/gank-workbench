"""Apply the existing project-copy format to files on an NTFS host."""
import os
from pathlib import Path, PureWindowsPath
import shutil
import stat
import tempfile

from project_transfer import Budget, HEADER, MAGIC, checked_name, copy_bytes, exact, excluded


def executable(path):
    # NTFS alternate streams preserve the guest bit across an export/import round trip.
    try:
        with open(str(path) + ":gank.unix-executable", "rb") as marker:
            return marker.read(2) == b"1"
    except FileNotFoundError:
        return path.suffix.lower() in (".sh", ".exe", ".cmd", ".bat")


def regular(info):
    return stat.S_ISREG(info.st_mode) and info.st_nlink == 1 and not (
        info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT)


def send(stream, folder):
    budget = Budget()
    def entry(kind, name, size=0):
        data = checked_name(name)
        budget.add(size)
        stream.write(HEADER.pack(kind, len(data), size))
        stream.write(data)

    def walk(path, parent):
        for item in path.iterdir():
            name = parent + item.name
            if excluded(item.name):
                continue
            info = item.lstat()
            if info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                continue
            if stat.S_ISDIR(info.st_mode):
                entry(1, name)
                walk(item, name + "/")
            elif regular(info):
                with item.open("rb") as src:
                    before = os.fstat(src.fileno())
                    if not regular(before) or not os.path.samestat(info, before) or not item.resolve().is_relative_to(folder):
                        raise ValueError("源文件在导入期间被替换。")
                    entry(3 if executable(item) else 2, name, before.st_size)
                    copy_bytes(src, stream, before.st_size)
                    after = os.fstat(src.fileno())
                    if (before.st_size, before.st_mtime_ns) != (after.st_size, after.st_mtime_ns):
                        raise ValueError("源文件在导入期间发生变化。")
    folder = folder.resolve(strict=True)
    stream.write(MAGIC)
    walk(folder, "")
    stream.write(HEADER.pack(0, 0, 0))
    stream.flush()


def receive(stream, folder, check):
    if exact(stream, len(MAGIC)) != MAGIC:
        raise ValueError("导出数据头无效。")
    stage = Path(tempfile.mkdtemp(prefix=".workbench-", dir=folder))
    destination = folder / ("工作区导出-" + stage.name.removeprefix(".workbench-"))
    budget = Budget()
    try:
        while True:
            kind, count, size = HEADER.unpack(exact(stream, HEADER.size))
            if (kind, count, size) == (0, 0, 0):
                break
            if kind not in (1, 2, 3) or not 0 < count <= 4096 or kind == 1 and size:
                raise ValueError("导出条目无效。")
            budget.add(size)
            name = exact(stream, count).decode()
            checked_name(name)
            for part in name.split("/"):
                if (any(ord(ch) < 32 or ch in '<>:"\\|?*' for ch in part)
                        or part.endswith((" ", ".")) or PureWindowsPath(part).is_reserved()):
                    raise ValueError("项目包含 Windows 无法表示的文件名。")
            path = stage / name
            if kind == 1:
                path.mkdir()
            else:
                with path.open("xb") as out:
                    copy_bytes(stream, out, size)
                if (kind == 3) != executable(path):
                    with open(str(path) + ":gank.unix-executable", "wb") as marker:
                        marker.write(b"1" if kind == 3 else b"0")
        check()
        stage.rename(destination)
        return destination
    finally:
        if stage.exists():
            shutil.rmtree(stage)
