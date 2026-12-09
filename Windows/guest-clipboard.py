"""Exchange X11 clipboard data on request over the desktop user's private session."""
import resource
import subprocess
import sys
import tempfile
from pathlib import Path

sys.path[:0] = [str(p) for p in Path(__file__).parent.glob("*.whl")]
from Xlib import display
from Xlib.ext import xfixes

LIMIT = 32 * 1024 * 1024
XCLIP = ["/run/workbench-xclip/usr/bin/xclip", "-selection", "clipboard"]
FORMATS = {"text": "UTF8_STRING", "png": "image/png"}


def read_target(target):
    def bound_output():
        resource.setrlimit(resource.RLIMIT_FSIZE, (LIMIT + 1, LIMIT + 1))
    with tempfile.TemporaryFile() as out:
        result = subprocess.run(XCLIP + ["-out", "-target", target], stdout=out, stderr=subprocess.DEVNULL,
                                timeout=5, preexec_fn=bound_output)
        if result.returncode or out.tell() > LIMIT:
            return None
        out.seek(0)
        return out.read()


def main():
    dpy = display.Display()
    dpy.xfixes_query_version()
    dpy.xfixes_select_selection_input(dpy.screen().root, dpy.intern_atom("CLIPBOARD"),
                                      xfixes.XFixesSetSelectionOwnerNotifyMask)
    seq = 0
    src, dest = sys.stdin.buffer, sys.stdout.buffer
    while line := src.readline(80):
        parts = line.decode("ascii").split()
        op = parts[0]
        kind, data = "none", b""
        if op == "put":
            kind, size = parts[1], int(parts[2])
            if not 0 <= size <= LIMIT or kind not in FORMATS:
                raise ValueError("Invalid clipboard transfer")
            data = src.read(size)
            if len(data) != size:
                return
            subprocess.run(XCLIP + ["-in", "-target", FORMATS[kind]], input=data, check=True,
                           stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
            kind, data = "none", b""
        elif op == "get":
            targets = (read_target("TARGETS") or b"").splitlines()
            for fmt in ("png", "text"):
                if FORMATS[fmt].encode() in targets:
                    value = read_target(FORMATS[fmt])
                    if value is not None:
                        kind, data = fmt, value
                        break
        elif op != "peek":
            raise ValueError("Unknown clipboard operation")
        dpy.sync()
        while dpy.pending_events():
            dpy.next_event()
            seq += 1
        dest.write(f"{seq} {kind} {len(data)}\n".encode() + data)
        dest.flush()


if __name__ == "__main__":
    main()
