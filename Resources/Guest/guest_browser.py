#!/usr/bin/env python3
"""Guest-only login browser. The host sees pixels, the page origin and input events."""

import fcntl
import json
import math
import os
import select
import shutil
import signal
import socket
import socketserver
import tempfile
import threading
import time
from urllib.parse import urlsplit

PORT = 17896
LOCAL = "/run/workbench-browser/open.sock"
WIDTH, HEIGHT = 1024, 720
OAUTH_HOSTS = {
    "claude.ai",
    "claude.com",
    "platform.claude.com",
    "console.anthropic.com",
    "platform.anthropic.com",
}


def official_auth_url(value):
    if not isinstance(value, str) or len(value) > 8192 or any(ord(ch) <= 32 or ch == "\\" for ch in value):
        return False
    try:
        u = urlsplit(value)
        return (
            u.scheme == "https"
            and u.netloc.lower() in OAUTH_HOSTS
            and u.path.rstrip("/")
            in {"/oauth/authorize", "/cai/oauth/authorize", "/oauth/device", "/cai/oauth/device"}
            and bool(u.query)
        )
    except ValueError:
        return False


class Browser:
    def __init__(self):
        self.lock = threading.RLock()
        self.pid = None
        self.reader = self.writer = None
        self.profile = None
        self.rx = b""
        self.last_id = 0
        self.session = self.target = None

    def close(self):
        if self.pid:
            try:
                os.killpg(self.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
            for _ in range(15):
                try:
                    if os.waitpid(self.pid, os.WNOHANG)[0]:
                        break
                except ChildProcessError:
                    break
                time.sleep(0.04)
            else:
                try:
                    os.killpg(self.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                try:
                    os.waitpid(self.pid, 0)
                except ChildProcessError:
                    pass
        for fd in (self.reader, self.writer):
            if fd is not None:
                os.close(fd)
        if self.profile:
            shutil.rmtree(self.profile, ignore_errors=True)
        self.pid = self.reader = self.writer = self.profile = None
        self.rx = b""
        self.session = self.target = None

    def start(self):
        self.close()
        self.profile = tempfile.mkdtemp(prefix="session-", dir=os.path.dirname(LOCAL))
        r1, w1 = os.pipe()
        r2, w2 = os.pipe()
        # Avoid overlapping target descriptors 3/4 even if this class is run in a test.
        cin = fcntl.fcntl(r1, fcntl.F_DUPFD_CLOEXEC, 10)
        cout = fcntl.fcntl(w2, fcntl.F_DUPFD_CLOEXEC, 10)
        self.reader, self.writer = r2, w1
        argv = [
            "/usr/bin/chromium-browser",
            "--headless=new",
            "--remote-debugging-pipe",
            # This VM has no graphics device. Alpine ships the CPU renderer separately.
            "--use-gl=angle",
            "--use-angle=swiftshader",
            "--disable-features=NetworkTimeServiceQuerying,PreconnectToSearch",
            "--no-first-run",
            "--no-default-browser-check",
            "--disable-background-networking",
            "--disable-sync",
            "--disable-extensions",
            "--disable-component-update",
            "--disable-breakpad",
            "--password-store=basic",
            "--disable-session-crashed-bubble",
            f"--user-data-dir={self.profile}",
            f"--window-size={WIDTH},{HEIGHT}",
            "--proxy-server=http://127.0.0.1:17895",
            "about:blank",
        ]
        actions = [
            (os.POSIX_SPAWN_DUP2, cin, 3),
            (os.POSIX_SPAWN_DUP2, cout, 4),
            (os.POSIX_SPAWN_OPEN, 0, "/dev/null", os.O_RDONLY, 0),
            (os.POSIX_SPAWN_OPEN, 1, "/dev/null", os.O_WRONLY, 0),
            (os.POSIX_SPAWN_OPEN, 2, "/dev/null", os.O_WRONLY, 0),
        ]
        try:
            env = {**os.environ, "TMPDIR": self.profile}
            self.pid = os.posix_spawn(argv[0], argv, env, file_actions=actions, setpgroup=0)
        finally:
            for fd in (r1, w2, cin, cout):
                os.close(fd)

    def call(self, method, params=None, tab=False):
        self.last_id += 1
        request = {"id": self.last_id, "method": method, "params": params or {}}
        if tab:
            request["sessionId"] = self.session
        payload = json.dumps(request).encode() + b"\0"
        while payload:
            payload = payload[os.write(self.writer, payload) :]
        deadline = time.monotonic() + 7
        while True:
            while b"\0" in self.rx:
                line, self.rx = self.rx.split(b"\0", 1)
                reply = json.loads(line)
                if reply.get("id") == self.last_id:
                    if "error" in reply:
                        raise ValueError("浏览器操作没有完成")
                    return reply.get("result", {})
            timeout = deadline - time.monotonic()
            if timeout <= 0 or not select.select([self.reader], [], [], timeout)[0]:
                raise TimeoutError("客机浏览器未及时响应")
            data = os.read(self.reader, 65536)
            if not data:
                raise EOFError("客机浏览器已关闭")
            self.rx += data
            if len(self.rx) > 10_000_000:
                raise ValueError("浏览器响应过大")

    def active(self):
        tabs = [t for t in self.call("Target.getTargets")["targetInfos"] if t["type"] == "page"]
        if not tabs:
            raise ValueError("浏览器没有可用页面")
        # OAuth providers may open a popup and then return to the original tab.
        t = next((t for t in tabs if self.target and t.get("openerId") == self.target), None)
        if t is None:
            t = next((t for t in tabs if t["targetId"] == self.target), tabs[0])
        if self.target != t["targetId"]:
            self.target = t["targetId"]
            self.session = self.call("Target.attachToTarget", {"targetId": self.target, "flatten": True})[
                "sessionId"
            ]
            self.call(
                "Emulation.setDeviceMetricsOverride",
                {"width": WIDTH, "height": HEIGHT, "deviceScaleFactor": 1, "mobile": False},
                tab=True,
            )
        return t

    def open(self, url):
        if not official_auth_url(url):
            raise ValueError("仅接受官方 Claude 授权地址")
        self.start()
        try:
            self.active()
            try:
                self.call("Page.navigate", {"url": url}, tab=True)
            except TimeoutError:
                # The browser continues navigating even if the proxy is slow.
                pass
        except Exception:
            self.close()
            raise

    def command(self, body):
        op = body.get("op")
        if op == "close":
            self.close()
            return {}
        if not self.pid:
            raise ValueError("等待 Claude Code 打开授权页")
        t = self.active()
        if op == "frame":
            capture = self.call(
                "Page.captureScreenshot", {"format": "jpeg", "quality": 72, "fromSurface": True}, tab=True
            )
            u = urlsplit(t["url"])
            origin = ""
            if u.scheme in ("http", "https") and u.hostname:
                host = "[" + u.hostname + "]" if ":" in u.hostname else u.hostname
                port = ":" + str(u.port) if u.port else ""
                origin = f"{u.scheme}://{host}{port}"
            return {"image": capture["data"], "width": WIDTH, "height": HEIGHT, "origin": origin}
        if op in ("click", "scroll"):
            x, y = body.get("x"), body.get("y")
            if not (isinstance(x, int) and isinstance(y, int) and 0 <= x < WIDTH and 0 <= y < HEIGHT):
                raise ValueError("坐标无效")
            if op == "click":
                for event in ("mousePressed", "mouseReleased"):
                    self.call(
                        "Input.dispatchMouseEvent",
                        {"type": event, "x": x, "y": y, "button": "left", "clickCount": 1},
                        tab=True,
                    )
            else:
                dy = body.get("dy")
                if not isinstance(dy, (int, float)) or not math.isfinite(dy):
                    raise ValueError("滚动距离无效")
                self.call(
                    "Input.dispatchMouseEvent",
                    {
                        "type": "mouseWheel",
                        "x": x,
                        "y": y,
                        "deltaX": 0,
                        "deltaY": max(-1800, min(1800, dy)),
                    },
                    tab=True,
                )
        elif op == "text":
            text = body.get("text")
            if not isinstance(text, str) or len(text) > 16_384:
                raise ValueError("输入过长")
            self.call("Input.insertText", {"text": text}, tab=True)
        elif op == "key":
            key = body.get("key", "")
            modifiers = 0
            while "+" in key:
                mod, key = key.split("+", 1)
                bit = {"ctrl": 2, "control": 2, "shift": 8, "alt": 1, "meta": 4, "cmd": 4}.get(mod.lower())
                if bit is None:
                    raise ValueError("暂不支持此组合键")
                modifiers |= bit
            known = {
                "Enter": 13,
                "Tab": 9,
                "Backspace": 8,
                "Delete": 46,
                "Escape": 27,
                "ArrowLeft": 37,
                "ArrowUp": 38,
                "ArrowRight": 39,
                "ArrowDown": 40,
                "Home": 36,
                "End": 35,
                "PageUp": 33,
                "PageDown": 34,
                "Space": 32,
            }
            if known.get(key):
                code = known[key]
                physical = key
            elif len(key) == 1 and key.isascii() and key.isalpha():
                code = ord(key.upper())
                physical = "Key" + key.upper()
            else:
                raise ValueError("暂不支持此按键")
            for typ in ("keyDown", "keyUp"):
                params = {
                    "type": typ,
                    "key": " " if key == "Space" else key,
                    "code": physical,
                    "windowsVirtualKeyCode": code,
                    "nativeVirtualKeyCode": code,
                    "modifiers": modifiers,
                }
                if typ == "keyDown" and key == "Enter":
                    params["text"] = "\r"
                self.call("Input.dispatchKeyEvent", params, tab=True)
        else:
            raise ValueError("未知的浏览器操作")
        return {}


browser = Browser()


class Handler(socketserver.StreamRequestHandler):
    def handle(self):
        self.request.settimeout(10)
        local = self.server.address_family == socket.AF_UNIX
        if not local and self.client_address[0] != socket.VMADDR_CID_HOST:
            return
        try:
            data = self.rfile.readline(65_537)
            if len(data) > 65_536 or not data.endswith(b"\n"):
                return
            body = json.loads(data)
            with browser.lock:
                if local:
                    browser.open(body["url"])
                    result = {}
                else:
                    result = browser.command(body)
            reply = {"ok": True, **result}
        except (EOFError, BrokenPipeError):
            with browser.lock:
                browser.close()
            reply = {"ok": False, "error": "客机浏览器已关闭，请重新发起授权"}
        except (ValueError, TimeoutError, OSError, KeyError, TypeError) as exc:
            # Never echo URLs, inputs, cookies or raw browser/OS errors.
            message = (
                str(exc)
                if type(exc) in (ValueError, TimeoutError) and not isinstance(exc, json.JSONDecodeError)
                else "客机授权浏览器暂不可用"
            )
            reply = {"ok": False, "error": message}
        self.wfile.write(json.dumps(reply, ensure_ascii=False).encode() + b"\n")


class VSocketServer(socketserver.ThreadingMixIn, socketserver.TCPServer):
    daemon_threads = True
    address_family = socket.AF_VSOCK


def serve():
    if os.getuid() == 0:
        raise RuntimeError("拒绝以 root 启动浏览器")
    with (
        socketserver.UnixStreamServer(LOCAL, Handler) as opener,
        VSocketServer((socket.VMADDR_CID_ANY, PORT), Handler) as frontend,
    ):
        os.chmod(LOCAL, 0o666)
        threading.Thread(target=opener.serve_forever, daemon=True).start()
        frontend.serve_forever()


if __name__ == "__main__":
    serve()
