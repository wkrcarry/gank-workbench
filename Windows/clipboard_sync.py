"""Synchronize text and PNG only while this desktop is the active Windows window."""
from contextlib import contextmanager
import io
import threading

from PIL import Image
import win32clipboard as clip
import win32con

LIMIT = 32 * 1024 * 1024


class WindowsClipboard:
    sequence = staticmethod(clip.GetClipboardSequenceNumber)

    def __init__(self, hwnd):
        self.hwnd = hwnd
        self.png = clip.RegisterClipboardFormat("PNG")

    @contextmanager
    def opened(self):
        clip.OpenClipboard(self.hwnd)
        try:
            yield
        finally:
            clip.CloseClipboard()

    def read(self):
        with self.opened():
            if clip.IsClipboardFormatAvailable(win32con.CF_HDROP):
                return None
            if clip.IsClipboardFormatAvailable(self.png):
                data = clip.GetClipboardData(self.png)
                return ("png", data) if len(data) <= LIMIT else None
            if clip.IsClipboardFormatAvailable(win32con.CF_DIB):
                with Image.open(io.BytesIO(clip.GetClipboardData(win32con.CF_DIB))) as image:
                    if image.width * image.height > LIMIT // 4:
                        return None
                    out = io.BytesIO()
                    image.save(out, "PNG")
                    return "png", out.getvalue()
            if clip.IsClipboardFormatAvailable(win32con.CF_UNICODETEXT):
                return "text", clip.GetClipboardData(win32con.CF_UNICODETEXT).encode("utf-8")
        return None

    def write(self, kind, data, allowed):
        if kind == "png":
            with Image.open(io.BytesIO(data), formats=["PNG"]) as image:
                if image.width * image.height > LIMIT // 4:
                    return False
                bitmap = io.BytesIO()
                image.convert("RGB").save(bitmap, "BMP")
        else:
            value = data.decode("utf-8")
        with self.opened():
            if not allowed():
                return False
            clip.EmptyClipboard()
            if kind == "text":
                clip.SetClipboardText(value, win32con.CF_UNICODETEXT)
            else:
                clip.SetClipboardData(self.png, data)
                clip.SetClipboardData(win32con.CF_DIB, bitmap.getvalue()[14:])
            return True


class ClipboardChannel:
    def __init__(self, channel):
        self.channel = channel
        self.stream = channel.makefile("rb")
        channel.settimeout(10)

    def request(self, op, payload=None):
        if payload is None:
            self.channel.sendall(op.encode() + b"\n")
        else:
            kind, data = payload
            self.channel.sendall(f"put {kind} {len(data)}\n".encode() + data)
        header = self.stream.readline(128)
        if not header:
            detail = self.channel.makefile_stderr("rb").read(8192).decode(errors="replace")
            raise RuntimeError("客机剪贴板助手已退出。" + detail)
        seq, kind, length = header.decode().split()
        length = int(length)
        if not 0 <= length <= LIMIT or kind not in ("text", "png", "none"):
            raise ValueError("无效的剪贴板响应。")
        data = self.stream.read(length) if length else b""
        if len(data) != length:
            raise EOFError("剪贴板连接已关闭。")
        return int(seq), (kind, data) if kind != "none" else None


class ClipboardSync:
    def __init__(self, session, host, focus_token):
        self.session, self.host, self.focus_token = session, host, focus_token
        self.host_seq = self.guest_seq = None
        self.closed = threading.Event()

    def tick(self, guest):
        token = self.focus_token()
        if token is None:
            return
        current = self.host.sequence()
        def active():
            return self.focus_token() == token and self.host.sequence() == current
        if current != self.host_seq:
            payload = self.host.read()
            if not active():
                return
            if payload and len(payload[1]) <= LIMIT:
                self.guest_seq, _ = guest.request("put", payload)
            self.host_seq = current
        else:
            observed, _ = guest.request("peek")
            if observed != self.guest_seq and active():
                observed, payload = guest.request("get")
                if payload:
                    if not active() or not self.host.write(*payload, active):
                        return
                    self.host_seq = self.host.sequence()
                self.guest_seq = observed

    def run(self):
        try:
            with self.session.channel("runuser -u sandbox -- env DISPLAY=:0 python3 /run/workbench/guest-clipboard.py") as ch:
                guest = ClipboardChannel(ch)
                while not self.closed.wait(.25) and not self.session.stop_requested.is_set():
                    try:
                        self.tick(guest)
                    except OSError:
                        if ch.closed:
                            break
                        raise
                    except clip.error:
                        continue  # Another foreground application briefly owns OpenClipboard.
        except Exception as error:
            if not self.closed.is_set() and not self.session.stop_requested.is_set():
                self.session.report(f"剪贴板同步已停止：{error}")
