"""Proxy-only egress checks and expiring guest connection leases."""
import ctypes
from email.utils import parsedate_to_datetime
from ipaddress import IPv4Address
import json
import os
import re
import socket
import subprocess
import threading
import time
from urllib.parse import urlsplit


def endpoint(value):
    if not value.strip():
        return ""
    url = urlsplit(value if "://" in value else "http://" + value)
    if (url.scheme != "http" or not url.hostname or url.port is None or not url.port
            or url.username is not None or url.password is not None or url.path not in ("", "/")
            or url.query or url.fragment or not re.fullmatch(r"[a-zA-Z0-9.:-]+", url.hostname)):
        raise ValueError("请输入无需认证的 HTTP 代理地址和端口。")
    host = f"[{url.hostname}]" if ":" in url.hostname else url.hostname
    return f"http://{host}:{url.port}"


class RateLimit(ValueError):
    def __init__(self, provider, until):
        self.provider, self.until = provider, until
        retry = time.strftime("%Y-%m-%d %H:%M:%S", time.localtime(until))
        super().__init__(f"{provider} 当前限流，下一次可查询时间为 {retry}。")

    @classmethod
    def from_reply(cls, reply):
        value = reply.get("retry_after", "")
        now = time.time()
        if value.isascii() and value.isdecimal() and len(value) <= 10 and int(value) <= 0xffffffff:
            until = now + int(value)
        else:
            try:
                until = parsedate_to_datetime(value).timestamp()
                time.localtime(until)
            except (ValueError, OSError, OverflowError, TypeError):
                until = now + 3600
        return cls(reply["provider"], until)


def helper_reply(helper, request):
    # Up to four consecutive HTTPS calls have independent five-second deadlines.
    limit = 15 if request["operation"] in ("measure", "locate") else 5
    proc = subprocess.run([helper], input=json.dumps(request).encode(), capture_output=True,
                          creationflags=subprocess.CREATE_NO_WINDOW, check=True, timeout=limit,
                          env={"SystemRoot": os.environ["SystemRoot"]})
    reply = json.loads(proc.stdout)
    if reply["state"] != "passed":
        if reply.get("provider"):
            raise RateLimit.from_reply(reply)
        if reply.get("timed_out") is True:
            raise TimeoutError(reply["message"])
        raise ValueError(reply["message"])
    return reply


def policy(helper, sample, scope, anchor=None, operation="validate"):
    helper_reply(helper, dict(operation=operation, scope=scope, observation=sample, anchor=anchor))


def observe(helper, proxy, scope, anchor=None):
    from store import DATA, Lock, atomic_json
    request = dict(proxy=endpoint(proxy), scope="any")
    measured = helper_reply(helper, dict(request, operation="measure"))["observation"]
    ip = str(IPv4Address(measured["ip"]))
    folder = DATA / "geo-cache-v1"
    path = folder / (ip + ".json")
    deadline = time.monotonic() + 12
    while True:
        try:
            lock = Lock(folder / (ip + ".lock"))
            break
        except ValueError:
            if time.monotonic() >= deadline:
                raise ValueError("等待同一出口的位置检测超时。") from None
            time.sleep(.1)
    try:
        try:
            entry = json.loads(path.read_text(encoding="utf8"))
        except (FileNotFoundError, UnicodeError, ValueError):
            entry = {}
        if not isinstance(entry, dict):
            entry = {}
        now = time.time()
        if isinstance(entry.get("until"), (int, float)) and entry["until"] > now:
            raise RateLimit(entry["provider"], entry["until"])
        sample = entry.get("location")
        if not (isinstance(sample, dict) and sample.get("ip") == ip
                and isinstance(entry.get("observed"), (int, float)) and 0 <= now - entry["observed"] < 900):
            try:
                sample = helper_reply(helper, dict(request, operation="locate", observation=measured))["observation"]
            except RateLimit as error:
                atomic_json(path, dict(provider=error.provider, until=error.until))
                raise
            atomic_json(path, dict(observed=time.time(), location=sample))
    finally:
        lock.close()
    return helper_reply(helper, dict(operation="validate", scope=scope, observation=sample, anchor=anchor))["observation"]


def pump(reader, writer):
    while data := reader(65536):
        writer(data)


class Gate:
    def __init__(self, helper, proxy, rule, report, desktop=False):
        self.desktop = desktop
        self.probes_only = desktop
        self.guest_check = None
        self.check_lock = threading.Lock()
        self.helper, self.proxy, self.rule, self.report = helper, proxy, rule, report
        self.lock = threading.RLock()
        self.active = set()
        self.slots = threading.BoundedSemaphore(32)
        self.expiry = 0
        self.generation = 0
        self.zone = None
        self.closed = threading.Event()
        self.recheck = threading.Event()
        self.handles = []
        self.callback = None

    def revoke(self):
        with self.lock:
            self.generation += 1
            self.probes_only = self.desktop
            self.expiry = 0
            for conn in tuple(self.active):
                try:
                    conn.shutdown(socket.SHUT_RDWR)
                except OSError:
                    pass
                conn.close()

    def check(self):
        with self.check_lock:
            try:
                return self._check()
            except Exception:
                self.revoke()
                raise

    def _check(self):
        with self.lock:
            generation = self.generation
        sample = observe(self.helper, self.proxy, self.rule["scope"], self.rule.get("anchor"))
        policy(self.helper, sample, self.rule["scope"], self.rule.get("anchor"))
        with self.lock:
            if generation != self.generation or self.closed.is_set():
                raise ValueError("网络路径已变化，等待重新检测。")
            if self.zone and sample["timezone"] != self.zone:
                raise ValueError("出口时区已改变，请重启工作区。")
            self.zone = sample["timezone"]
            if not self.rule.get("anchor"):
                self.rule["anchor"] = sample
            if self.desktop:
                if self.guest_check is None:
                    return sample
                if self.probes_only or self.expiry <= time.monotonic():
                    self.probes_only = True
                    self.expiry = time.monotonic() + 25
        if self.desktop:
            self.guest_check()
        with self.lock:
            if self.closed.is_set() or generation != self.generation:
                raise ValueError("复核期间网络路径已变化。")
            self.probes_only = False
            self.expiry = time.monotonic() + 90
        return sample

    def start(self):
        def changed(*_):
            self.revoke()
            self.recheck.set()
        callback_type = ctypes.WINFUNCTYPE(None, ctypes.c_void_p, ctypes.c_void_p, ctypes.c_int)
        self.callback = callback_type(changed)
        for name in ("NotifyRouteChange2", "NotifyUnicastIpAddressChange"):
            handle = ctypes.c_void_p()
            if getattr(ctypes.windll.iphlpapi, name)(0, self.callback, None, False, ctypes.byref(handle)):
                self.close()
                raise OSError("无法监视 Windows 网络路径。")
            self.handles.append(handle)
        self.check()
        threading.Thread(target=self.monitor, daemon=True).start()
        threading.Thread(target=self.expire, daemon=True).start()

    def expire(self):
        while not self.closed.wait(.25):
            with self.lock:
                if self.expiry and self.expiry <= time.monotonic():
                    self.revoke()
                    self.report("联网许可已到期，已断开沙盒代理。")

    def monitor(self):
        interval = 60
        while not self.closed.is_set():
            self.recheck.wait(interval)
            self.recheck.clear()
            if self.closed.is_set():
                return
            try:
                self.check()
                self.report("出口复检通过。")
                interval = 60
            except Exception as error:
                self.report(str(error))
                interval = 15

    def forward(self, channel, *_):
        with self.lock:
            if time.monotonic() >= self.expiry or not self.slots.acquire(blocking=False):
                channel.close()
                return
            generation = self.generation
            restricted = self.probes_only
        def relay():
            conn = None
            try:
                header = b""
                if restricted:
                    channel.settimeout(5)
                    while b"\r\n\r\n" not in header and len(header) < 4096:
                        chunk = channel.recv(4096 - len(header))
                        if not chunk:
                            return
                        header += chunk
                    first, separator, tail = header.partition(b"\r\n\r\n")
                    parts = first.split(b"\r\n", 1)[0].split(b" ")
                    if (not separator or len(parts) != 3 or parts[0] != b"CONNECT" or parts[2] not in (b"HTTP/1.0", b"HTTP/1.1")
                            or parts[1] not in (b"ipv4.icanhazip.com:443", b"api.ipify.org:443")):
                        return
                    header = b"CONNECT " + parts[1] + b" HTTP/1.1\r\nHost: " + parts[1] + b"\r\n\r\n" + tail
                    channel.settimeout(None)
                dest = urlsplit(self.proxy)
                conn = socket.create_connection((dest.hostname, dest.port), timeout=8)
                with self.lock:
                    if generation != self.generation or time.monotonic() >= self.expiry:
                        return
                    self.active.add(conn)
                if header:
                    conn.sendall(header)
                conn.settimeout(None)
                def upstream():
                    try:
                        pump(channel.recv, conn.sendall)
                        conn.shutdown(socket.SHUT_WR)
                    except (OSError, EOFError):
                        pass
                threading.Thread(target=upstream, daemon=True).start()
                pump(conn.recv, channel.sendall)
            except (OSError, EOFError):
                pass
            finally:
                channel.close()
                if conn:
                    with self.lock:
                        self.active.discard(conn)
                    conn.close()
                self.slots.release()
        threading.Thread(target=relay, daemon=True).start()

    def close(self):
        self.closed.set()
        self.recheck.set()
        self.revoke()
        for handle in self.handles:
            ctypes.windll.iphlpapi.CancelMibChangeNotify2(handle)
        self.handles.clear()
