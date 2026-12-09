"""Grow the mounted workspace ext4 online, using the host volume's actual free space."""
import errno
import fcntl
import os
from pathlib import Path
import struct
import sys
import time


GIB = 1 << 30
TRIGGER = 3 * GIB // 2
STEP = 2 * GIB
HOST_RESERVE = 2 * GIB
# Linux ext4 ioctl, _IOW('f', 16, __u64); it takes a filesystem block count.
EXT4_IOC_RESIZE_FS = 0x40086610


class ResizeStopped(Exception):
    """Stop automatic growth for this session if filesystem integrity is uncertain."""


def block_count(sb):
    return struct.unpack_from("<I", sb, 4)[0] | (struct.unpack_from("<I", sb, 336)[0] << 32)


def aligned_target(sb, limit):
    # Adding only part of a flex group can leave invalid bitmap/GDT metadata
    # on the bundled kernel. Honor ext4's geometry, including on older disks.
    first, = struct.unpack_from("<I", sb, 20)
    per_group, = struct.unpack_from("<I", sb, 32)
    features, = struct.unpack_from("<I", sb, 96)
    log_groups = sb[372] if features & 0x200 else 0
    if not per_group or log_groups > 31:
        raise ResizeStopped("系统盘的块组参数无效，已暂停自动扩容。")
    alignment = per_group << log_groups
    return first + (limit - first) // alignment * alignment


def needs_growth(fs):
    # Low inode availability can exhaust a workspace full of small files first.
    return fs.f_bavail * fs.f_frsize < TRIGGER or fs.f_favail < 32768


def grow_if_needed():
    root = os.statvfs("/")
    if not needs_growth(root):
        return None
    # The control share lives next to desktop.img, on the same host volume.
    host = os.statvfs("/run/hostctl")
    budget = host.f_bavail * host.f_frsize - HOST_RESERVE - root.f_bavail * root.f_frsize
    if budget < 128 << 20:
        return "本机可用空间不足，已暂停系统盘扩容。"
    with open("/dev/vda", "rb", buffering=0) as disk:
        sb = os.pread(disk.fileno(), 1024, 1024)
    if sb[56:58] != b"\x53\xef" or sb[120:136].rstrip(b"\0") != b"WORKBENCH-DESK":
        raise ResizeStopped("无法识别 Debian 系统盘，已暂停自动扩容。")
    if struct.unpack_from("<H", sb, 58)[0] & 2:
        raise ResizeStopped("系统盘已标记文件系统错误，已暂停自动扩容。请先备份并离线检查。")
    log_size = struct.unpack_from("<I", sb, 24)[0]
    if log_size > 6:
        raise ResizeStopped("系统盘块大小无效，已暂停自动扩容。")
    block_size = 1024 << log_size
    blocks = block_count(sb)
    device_bytes = int(Path("/sys/class/block/vda/size").read_text()) * 512
    target = aligned_target(sb, min(device_bytes // block_size, blocks + min(STEP, budget) // block_size))
    if target <= blocks:
        return "剩余容量不足以增加一个完整块组，已暂停系统盘扩容。"
    fd = os.open("/", os.O_RDONLY | os.O_DIRECTORY)
    try:
        fcntl.ioctl(fd, EXT4_IOC_RESIZE_FS, struct.pack("=Q", target))
    except OSError as exc:
        if exc.errno in (errno.EINVAL, errno.EIO, errno.EROFS, errno.EUCLEAN):
            raise ResizeStopped(f"内核拒绝继续扩容，已保留系统盘。请先备份并离线检查（{exc}）。") from exc
        raise
    finally:
        os.close(fd)
    os.sync()
    with open("/dev/vda", "rb", buffering=0) as disk:
        actual = block_count(os.pread(disk.fileno(), 1024, 1024))
    if actual != target:
        raise ResizeStopped("系统盘容量与扩容目标不一致，已暂停自动扩容。请先备份并离线检查。")
    return f"Debian 系统盘已在线扩容至 {actual * block_size / GIB:.1f} GiB。"


if __name__ == "__main__":
    previous = None
    while True:
        try:
            message = grow_if_needed()
        except ResizeStopped as exc:
            print(f"[workbench] {exc}", flush=True)
            break
        except (OSError, ValueError, struct.error) as exc:
            # A full host or a transient resize failure must not lose an existing session.
            message = f"Debian 系统盘扩容暂未完成：{exc}"
        if message and message != previous:
            print(f"[workbench] {message}", flush=True)
        if "--once" in sys.argv:
            break
        previous = message
        time.sleep(1 if not message else 5)
