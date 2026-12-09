"""Exchange regular project files on the one-time block device. No host paths are accepted."""
import os
from pathlib import Path
import shutil
import stat
import struct
import sys
import uuid

MAGIC = b"WBPROJECT1\n"
HEADER = struct.Struct(">BIQ")
MAX_BYTES = 1024**3
MAX_ENTRIES = 100_000
EXCLUDED = {".git", ".hg", ".svn", ".ssh", ".gnupg", ".aws", ".claude", ".ds_store", ".env",
            ".claude.json", ".netrc", ".npmrc", ".pypirc", ".git-credentials", ".docker", ".kube"}


def excluded(name):
    low = name.lower()
    return low in EXCLUDED or low.startswith(".env.") or low.endswith((".pem", ".key", ".p12", ".pfx"))


def checked_name(text):
    raw = text.encode("utf-8")
    parts = text.split("/")
    if (len(raw) > 4096 or len(parts) > 256 or "\0" in text
            or any(p in ("", ".", "..") or len(p.encode()) > 255 or excluded(p) for p in parts)):
        raise ValueError("Invalid project path")
    return raw


def exact(stream, size):
    data = stream.read(size)
    if len(data) != size:
        raise EOFError("Incomplete project transfer")
    return data


def copy_bytes(source, destination, size):
    while size:
        data = exact(source, min(size, 64 * 1024))
        destination.write(data)
        size -= len(data)


class Budget:
    def __init__(self):
        self.entries = 0
        self.size = 0

    def add(self, size):
        self.entries += 1
        self.size += size
        if self.entries > MAX_ENTRIES or self.size > MAX_BYTES:
            raise ValueError("Project exceeds 100,000 entries or 1 GiB")


def receive(stream, parent):
    if exact(stream, len(MAGIC)) != MAGIC:
        raise ValueError("Invalid project transfer")
    parent.mkdir(mode=0o700, exist_ok=True)
    if parent.is_symlink():
        raise ValueError("Invalid project storage")
    # No interactive guest or other sandbox processes run during a transfer boot.
    # The fresh tree only contains files/directories made by this decoder.
    identifier = uuid.uuid4().hex
    target = parent / identifier
    target.mkdir(mode=0o700)
    budget = Budget()
    try:
        while True:
            kind, path_size, size = HEADER.unpack(exact(stream, HEADER.size))
            if (kind, path_size, size) == (0, 0, 0):
                return identifier
            if kind not in (1, 2, 3) or not 0 < path_size <= 4096 or (kind == 1 and size):
                raise ValueError("Invalid project entry")
            budget.add(size)
            name = exact(stream, path_size).decode("utf-8")
            checked_name(name)
            path = target / name
            if kind == 1:
                path.mkdir(mode=0o700)
            else:
                with path.open("xb") as output:
                    os.fchmod(output.fileno(), 0o700 if kind == 3 else 0o600)
                    copy_bytes(stream, output, size)
    except BaseException:
        shutil.rmtree(target)
        raise


def send(stream, directory):
    budget = Budget()
    stream.write(MAGIC)

    def write_entry(kind, relative, size=0):
        raw = checked_name(relative)
        budget.add(size)
        stream.write(HEADER.pack(kind, len(raw), size))
        stream.write(raw)

    def walk(folder, prefix):
        with os.scandir(folder) as entries:
            for entry in entries:
                if excluded(entry.name):
                    continue
                relative = prefix + entry.name
                info = entry.stat(follow_symlinks=False)
                if stat.S_ISDIR(info.st_mode):
                    write_entry(1, relative)
                    walk(entry.path, relative + "/")
                elif stat.S_ISREG(info.st_mode) and info.st_nlink == 1:
                    fd = os.open(entry.path, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
                    with os.fdopen(fd, "rb") as source:
                        stable = os.fstat(fd)
                        if (not stat.S_ISREG(stable.st_mode) or stable.st_nlink != 1
                                or (stable.st_dev, stable.st_ino) != (info.st_dev, info.st_ino)):
                            raise ValueError("Project file changed during export")
                        write_entry(3 if stable.st_mode & 0o111 else 2, relative, stable.st_size)
                        copy_bytes(source, stream, stable.st_size)
                        after = os.fstat(fd)
                        if (after.st_size, after.st_mtime_ns) != (stable.st_size, stable.st_mtime_ns):
                            raise ValueError("Project file changed during export")

    if directory.is_symlink() or not directory.is_dir():
        raise ValueError("Invalid project directory")
    walk(directory, "")
    stream.write(HEADER.pack(0, 0, 0))
    stream.flush()


if __name__ == "__main__":
    mode, folder = sys.argv[1:]
    if mode == "import":
        print(receive(sys.stdin.buffer, Path(folder)))
    elif mode == "export":
        send(sys.stdout.buffer, Path(folder))
    else:
        raise ValueError("Invalid transfer mode")
