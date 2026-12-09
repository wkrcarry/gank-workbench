"""Pin Explorer's selected files and stream their contents over the private VM channel."""
from contextlib import ExitStack
import json
import msvcrt
import os
from pathlib import Path
import stat
import time
from uuid import uuid4

import win32con
import win32file


LIMIT = 100 * 1024 * 1024


class DesktopDrop(ExitStack):
    def __init__(self, paths):
        super().__init__()
        self.started = time.monotonic()
        self.id = str(uuid4())
        self.files = []
        total = 0
        if not 1 <= len(paths) <= 16:
            raise ValueError("每批可拖入 1 至 16 个普通文件。")
        try:
            for item in paths:
                path = Path(item)
                if (not path.is_absolute() or len(path.drive) != 2 or ":" in str(path)[2:]
                        or path.suffix.lower() in (".lnk", ".url") or len(path.name.encode()) > 255):
                    raise ValueError("请选择本机普通文件。")
                # Open the selected object itself and exclude concurrent writers/deletion.
                handle = win32file.CreateFile(str(path), win32con.GENERIC_READ, win32con.FILE_SHARE_READ,
                                              None, win32con.OPEN_EXISTING, win32file.FILE_FLAG_OPEN_REPARSE_POINT, None)
                try:
                    if win32file.GetFileType(handle) != win32con.FILE_TYPE_DISK:
                        raise ValueError("只支持普通文件。")
                    fd = msvcrt.open_osfhandle(handle.Detach(), os.O_RDONLY | os.O_BINARY)
                finally:
                    handle.Close()
                stream = self.enter_context(os.fdopen(fd, "rb"))
                info = os.fstat(fd)
                if not stat.S_ISREG(info.st_mode) or info.st_file_attributes & stat.FILE_ATTRIBUTE_REPARSE_POINT:
                    raise ValueError("文件夹和链接不能拖入。")
                total += info.st_size
                if total > LIMIT:
                    raise ValueError("每次拖入的文件合计不能超过 100 MiB。")
                self.files.append((path.name, stream, info))
        except BaseException:
            self.close()
            raise

    def send(self, session, point, focused):
        with session.channel("python3 /run/workbench/guest.py receive-drop") as ch:
            ch.settimeout(75)
            header = dict(id=self.id, names=[name for name, _, _ in self.files],
                          sizes=[info.st_size for _, _, info in self.files], x=point[0], y=point[1])
            ch.sendall(json.dumps(header).encode() + b"\n")
            for _, stream, info in self.files:
                remaining = info.st_size
                while remaining:
                    chunk = stream.read(min(remaining, 256 * 1024))
                    if not chunk:
                        raise ValueError("拖入期间文件发生了变化。")
                    ch.sendall(chunk)
                    remaining -= len(chunk)
                after = os.fstat(stream.fileno())
                if (after.st_size, after.st_mtime_ns) != (info.st_size, info.st_mtime_ns):
                    raise ValueError("拖入期间文件发生了变化。")
            attach = time.monotonic() - self.started < 5 and focused()
            ch.sendall(b"attach\n" if attach else b"save\n")
            ch.shutdown_write()
            result = ch.makefile("rb").read(32).strip()
            session.status(ch)
            if result not in (b"SAVED", b"ACCEPTED"):
                raise RuntimeError("未收到客机的文件投递确认。")
            return result.decode("ascii")
