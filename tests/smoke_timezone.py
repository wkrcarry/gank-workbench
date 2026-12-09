"""Exercise the application's exit policy in an Apple VM via a local-only HTTPS fixture.

Use scripts/build.sh --test-runner to enable the temporary CA and short lease.
No service here connects to the internet.
"""
import argparse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import secrets
import selectors
import subprocess
import tempfile
import threading
import time

from geo_fixture import GeoFixture


@contextmanager
def proxy(geo, token):
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_CONNECT(self):
            if not geo.handle_connect(self, self.path):
                self.send_error(403)

        def do_GET(self):
            if self.path == "http://workbench.example/check":
                self.send_response(200)
                self.end_headers()
                self.wfile.write(token.encode())
            elif self.path == "http://workbench.example/stream":
                self.send_response(200)
                self.send_header("Content-Length", "99999999")
                self.end_headers()
                self.server.stream_opened.set()
                try:
                    for _ in range(300):
                        self.wfile.write(b"x" * 512)
                        self.wfile.flush()
                        time.sleep(.1)
                except OSError:
                    pass
            else:
                self.send_error(403)

    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    server.stream_opened = threading.Event()
    threading.Thread(target=server.serve_forever, daemon=True).start()
    try:
        yield f"http://127.0.0.1:{server.server_port}", server.stream_opened
    finally:
        server.shutdown()
        server.server_close()


class Harness:
    def __init__(self, runner, assets, root, geo):
        self.runner = runner.resolve()
        self.assets = assets.resolve()
        self.state = root / "state"
        self.env = {**os.environ, "TZ": "Asia/Tokyo", "WORKBENCH_TEST_GEO_CA": str(geo.ca),
                    "WORKBENCH_TEST_FAST_CHECKS": "1"}

    def action(self, action, endpoint, *args, success=True):
        command = [self.runner, action, "--state", self.state, "--proxy", endpoint, *args]
        if action in {"exit-preview", "exit-bind"}:
            command.extend(["--assets", self.assets])
        p = subprocess.run(command, env=self.env, capture_output=True, timeout=25)
        assert (p.returncode == 0) == success, (action, p.returncode, p.stdout, p.stderr)
        if success and action in {"exit-status", "exit-preview"}:
            return json.loads(p.stdout)
        return None

    def args(self, state, endpoint=None, assets=None):
        args = [self.runner, "--state", state, "--assets", assets or self.assets, "--mode", "shell",
                "--memory-mib", "3072"]
        return args + ["--proxy", endpoint] if endpoint else args

    def denied_boot(self, endpoint, fresh=False):
        state = self.state / "unbound" if fresh else self.state
        p = subprocess.run(self.args(state, endpoint), env=self.env, capture_output=True,
                           stdin=subprocess.DEVNULL, timeout=25)
        assert p.returncode != 0 and b"[workbench] READY" not in p.stdout, (p.stdout[-600:], p.stderr)
        if fresh:
            assert not (state / "disk.img").exists()

    @contextmanager
    def guest(self, endpoint=None, assets=None):
        proc = subprocess.Popen(self.args(self.state, endpoint, assets), env=self.env, stdin=subprocess.PIPE,
                                stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
        try:
            with selectors.DefaultSelector() as selector:
                selector.register(proc.stdout, selectors.EVENT_READ)
                guest = Guest(proc, selector)
                guest.wait("[workbench] READY mode=shell", 175)
                time.sleep(.75)
                yield guest
                proc.stdin.write(b"exit\n")
                proc.stdin.flush()
                if proc.wait(timeout=25):
                    guest.buffer.extend(proc.stdout.read())
                    raise AssertionError(guest.buffer[-2200:].decode(errors="replace"))
        finally:
            if proc.poll() is None:
                subprocess.run([self.runner, "stop", "--state", self.state], capture_output=True, timeout=45)
                try:
                    proc.wait(timeout=8)
                except subprocess.TimeoutExpired:
                    proc.kill()
                    proc.wait()


class Guest:
    def __init__(self, proc, selector):
        self.proc = proc
        self.selector = selector
        self.buffer = bytearray()
        self.cursor = 0
        self.commands = 0

    def wait(self, message, timeout=20):
        pattern = message.encode()
        deadline = time.monotonic() + timeout
        while self.buffer.find(pattern, self.cursor) < 0 and time.monotonic() < deadline:
            if not self.selector.select(.5):
                continue
            data = os.read(self.proc.stdout.fileno(), 32768)
            if not data:
                break
            self.buffer.extend(data)
        match = self.buffer.find(pattern, self.cursor)
        if match < 0:
            raise AssertionError((message, self.diagnostics()))
        self.cursor = match + len(pattern)

    def diagnostics(self):
        lines = self.buffer.decode(errors="replace").splitlines()
        events = [line[-240:] for line in lines if "printf " not in line and
                  any(word in line for word in ("客机网络", "出口规则", "QA-DONE-"))]
        return events[-25:], lines[-5:]

    def command(self, cmd):
        self.commands += 1
        marker = f"QA-DONE-{self.commands}"
        line = cmd + f"; printf '\\nQA-DONE-%s=%s\\n' {self.commands} \"$?\"\n"
        self.proc.stdin.write(line.encode())
        self.proc.stdin.flush()
        self.wait(marker + "=")
        start = self.cursor
        self.wait("\n")
        assert self.buffer[start:self.cursor].strip() == b"0", (marker, self.diagnostics())


def verify_rules(h, geo, a, b):
    def scope(endpoint, rule):
        h.action("exit-set", endpoint, "--exit-scope", rule)

    def status(endpoint=a):
        return h.action("exit-status", endpoint)

    def bind(endpoint, observation, success=True):
        h.action("exit-bind", endpoint, "--expect-observation", json.dumps(observation), success=success)

    assert status()["scope"] == "country" and status().get("anchor") is None
    initial = h.action("exit-preview", a)
    assert [initial[k] for k in ("ip", "country", "region", "city", "timezone")] == [
        geo.ip, geo.country, geo.region, geo.city, geo.zone]
    assert geo.requests == [geo.primary, "ipwho.is"], geo.requests

    geo.requests.clear()
    geo.http_errors = {geo.primary, "ipwho.is"}
    assert h.action("exit-preview", a) == initial
    assert geo.requests == [geo.primary, geo.fallback, "ipwho.is", "api.ip.sb"], geo.requests
    geo.http_errors = set()
    assert status().get("anchor") is None

    scope(a, "fixed")
    bind(a, initial)
    assert status()["anchor"] == initial
    geo.ip = "93.184.216.35"
    h.denied_boot(a)
    bind(a, initial, success=False)
    assert status()["anchor"] == initial

    # A different endpoint retains a different scope and anchor after switching back.
    scope(b, "region")
    geo.region = "Massachusetts"
    geo.city = "Boston"
    second = h.action("exit-preview", b)
    bind(b, second)
    assert status(b)["scope"] == "region" and status(b)["anchor"] == second
    assert status()["scope"] == "fixed" and status()["anchor"] == initial
    geo.region = "New York"
    h.denied_boot(b)
    geo.region = second["region"]
    assert status(b)["anchor"] == second
    assert status(a.removeprefix("http://") + "/") == status()

    # Explicit rebind gets a fresh measurement and changes only the selected endpoint.
    bind(a, second)
    assert status()["anchor"] == second
    geo.ip, geo.region, geo.city = initial["ip"], initial["region"], initial["city"]
    bind(a, h.action("exit-preview", a))
    scope(a, "any")
    for field, value in [("zone", "invalid/zone"), ("country", ""), ("country", "CN"),
                         ("ip", "1.0.1.22"), ("location_ip", "93.184.216.36")]:
        old = getattr(geo, field)
        setattr(geo, field, value)
        h.denied_boot(a)
        h.denied_boot(a, fresh=True)
        setattr(geo, field, old)
        assert status()["anchor"] == initial
    assert not geo.invalid_paths, geo.invalid_paths
    scope(a, "country")
    geo.country = "CA"
    h.denied_boot(a)
    geo.country = initial["country"]
    scope(a, "city")
    geo.region = "Some other state"
    h.denied_boot(a)
    geo.region = initial["region"]
    assert status(b)["anchor"] == second


def verify_guest(h, geo, endpoint, stream_opened, token):
    h.action("exit-set", endpoint, "--exit-scope", "city")
    assert h.action("exit-status", endpoint).get("anchor") is None
    probes_before = len(geo.requests)
    with h.guest() as g:
        g.command('test "$TZ" = UTC && test "$(readlink /etc/localtime)" = /usr/share/zoneinfo/UTC')
    assert len(geo.requests) == probes_before

    fetch = """python3 -c 'import sys; from urllib.request import urlopen; sys.stdout.buffer.write(urlopen(sys.argv[1], timeout=4).read())'"""
    get = fetch + " http://workbench.example/check"
    stream = fetch + " http://workbench.example/stream"
    check = f'test "$({get})" = "{token}"'
    blocked = f"! {get} >/dev/null 2>&1"
    with h.guest(endpoint) as g:
        g.command('test "$TZ" = America/New_York && test "$(readlink /etc/localtime)" = /usr/share/zoneinfo/America/New_York')
        g.command(check)
        g.command(f"({stream} >/dev/null 2>&1; touch /tmp/stream-ended) & true")
        assert stream_opened.wait(5)
        geo.city = "Albany"  # same time zone, state, country and IP
        g.wait("城市", 18)
        g.wait("已断开客机网络")
        g.command(blocked + " && for n in 1 2 3 4 5; do test ! -f /tmp/stream-ended || break; sleep .2; done && test -f /tmp/stream-ended")
        geo.city = "New York"
        g.wait("已恢复客机网络", 25)
        g.command(check)

        # Confirm the runner has observed both timeouts. Its last good lease is
        # still valid at this point; the failed sample must not renew that lease.
        geo.timeouts = {geo.primary, geo.fallback}
        g.wait("当前联网许可未续期", 15)
        g.command(check)
        g.wait("出口检查许可已到期", 18)
        g.wait("已断开客机网络")
        g.command(blocked)
        geo.timeouts = set()
        g.wait("已恢复客机网络", 25)
        g.command(check)

        # A valid scope cannot compensate for a timezone different from the guest's running clock.
        geo.zone = "America/Chicago"
        g.wait("代理出口时区已改变", 14)
        g.wait("已断开客机网络")
        g.command(blocked)
        geo.zone = "America/New_York"
        g.wait("已恢复客机网络", 25)
        g.command(check)

        # Explicit provider errors deny egress on recheck even when the country matched before.
        geo.http_errors = {geo.primary, geo.fallback}
        g.wait("已断开客机网络", 14)
        g.command(blocked)
        geo.http_errors = set()
        g.wait("已恢复客机网络", 25)
        g.command(check)
    assert h.action("exit-status", endpoint)["anchor"]["city"] == "New York"

    # A shell can boot with an older seed. It must never gain egress without the
    # separate network-readiness report, even as fresh host measurements pass.
    with tempfile.TemporaryDirectory(prefix="workbench-no-net-report-") as temp:
        altered = Path(temp) / "Linux"
        subprocess.run(["cp", "-cR", h.assets, altered], check=True)
        session = altered / "seed/session.sh"
        script = session.read_text()
        assert script.count("NETWORK_READY") == 1
        session.write_text(script.replace("NETWORK_READY", "OTHER_STATUS"))
        with h.guest(endpoint, assets=altered) as g:
            g.command(blocked)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runner", type=Path, required=True)
    parser.add_argument("--assets", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="workbench-exit-rules-") as tmp:
        root = Path(tmp)
        geo = GeoFixture(root / "cert")
        token = secrets.token_hex(16)
        h = Harness(args.runner, args.assets, root, geo)
        with proxy(geo, token) as (a, _), proxy(geo, token) as (b, _), proxy(geo, token) as (live, stream_opened):
            verify_rules(h, geo, a, b)
            print("PASS provider fallback, measured IP consistency, mandatory country checks, scoped anchors, explicit rebind", flush=True)
            verify_guest(h, geo, live, stream_opened, token)
            print("PASS offline UTC, live same-zone city change, active socket revocation, lease expiry, restored egress, guest-readiness gate", flush=True)


if __name__ == "__main__":
    main()
