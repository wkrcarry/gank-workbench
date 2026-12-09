"""Exercise the application's exit policy in an Apple VM via a local-only HTTPS fixture.

Use scripts/build.sh --test-runner to enable the temporary CA and short lease.
No service here connects to the internet.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
from contextlib import contextmanager
from email.utils import formatdate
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
                    "WORKBENCH_TEST_FAST_CHECKS": "1", "WORKBENCH_TEST_GEO_TTL": "0"}

    def action(self, action, endpoint, *args, success=True):
        command = [self.runner, action, "--state", self.state, *args]
        if endpoint is not None:
            command.extend(["--proxy", endpoint])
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


def verify_consensus(h, geo, endpoint):
    geo.requests.clear()
    initial = h.action("exit-preview", endpoint)
    assert [initial[k] for k in ("ip", "country", "region", "city", "timezone")] == [
        geo.ip, geo.country, geo.region, geo.city, geo.zone]
    assert sorted(geo.requests) == sorted(geo.providers), geo.requests

    for host in geo.providers:
        geo.http_errors = {host}
        h.action("exit-preview", endpoint, success=False)
    geo.http_errors.clear()

    geo.echo_overrides[geo.secondary] = "93.184.216.35"
    h.action("exit-preview", endpoint, success=False)
    h.action("exit-bind", endpoint, "--expect-observation", json.dumps(initial), success=False)
    geo.echo_overrides.clear()
    for fields in ({"country_code": "CA"}, {"country_code": None}, {"ip": "93.184.216.35"},
                   {"timezone": "America/Los_Angeles"}, {"timezone": None}):
        geo.location_overrides["api.ip.sb"] = fields
        h.action("exit-preview", endpoint, success=False)
    geo.location_overrides.clear()

    geo.timeouts = {geo.secondary}
    h.action("exit-preview", endpoint, success=False)
    geo.timeouts.clear()
    assert h.action("exit-status", endpoint).get("anchor") is None
    assert h.action("exit-preview", endpoint) == initial
    return initial


def verify_geo_cache(h, geo, a, b):
    cache = geo.ca.parent / "geo-cache"
    previous = geo.ip
    geo.ip = "93.184.216.41"
    h.env["WORKBENCH_TEST_GEO_TTL"] = "900"

    def expire():
        path = cache / (geo.ip + ".json")
        record = json.loads(path.read_text())
        record["evidence"]["observed"] -= 901
        path.write_text(json.dumps(record))

    try:
        geo.requests.clear()
        # Simultaneous cold starts through different ports with the same
        # measured address should consume only one request to each geo service.
        with ThreadPoolExecutor(max_workers=2) as pool:
            results = list(pool.map(lambda proxy: h.action("exit-preview", proxy), (a, b)))
        assert results[0] == results[1] and results[0]["ip"] == geo.ip
        assert geo.requests.count(geo.primary) == geo.requests.count(geo.secondary) == 2
        assert geo.requests.count("ipwho.is") == geo.requests.count("api.ip.sb") == 1

        # Cached location cannot substitute for current proxy evidence.
        geo.http_errors = {geo.secondary}
        h.action("exit-preview", a, success=False)
        geo.http_errors.clear()
        geo.ip = "93.184.216.42"
        geo.location_overrides["api.ip.sb"] = {"timezone": "America/Indianapolis"}
        geo.zone = "America/Indiana/Indianapolis"
        sample = h.action("exit-preview", b)
        assert sample["ip"] == geo.ip and sample["timezone"] == "America/Indiana/Indianapolis"
        assert geo.requests.count("ipwho.is") == geo.requests.count("api.ip.sb") == 2
        expire()
        geo.location_overrides["api.ip.sb"] = {"timezone": "America/New_York"}
        h.action("exit-preview", b, success=False)
        geo.location_overrides.clear()
        for retry in ("120", formatdate(time.time() + 120, usegmt=True)):
            geo.retry_after["ipwho.is"] = retry
            started = time.time()
            h.action("exit-preview", a, success=False)
            record_path = cache / (geo.ip + ".json")
            record = json.loads(record_path.read_text())
            assert abs(record["rateLimit"]["until"] - started - 120) < 4, record
            attempts = geo.requests.count("ipwho.is")
            geo.retry_after.clear()
            h.action("exit-preview", b, success=False)
            assert geo.requests.count("ipwho.is") == attempts
            record["rateLimit"]["until"] = time.time() - 1
            record_path.write_text(json.dumps(record))
            assert h.action("exit-preview", a)["ip"] == geo.ip
            expire()
    finally:
        h.env["WORKBENCH_TEST_GEO_TTL"] = "0"
        geo.ip, geo.zone = previous, "America/New_York"
        geo.http_errors.clear()
        geo.location_overrides.clear()
        geo.retry_after.clear()


def verify_rules(h, geo, a, b):
    def scope(endpoint, rule):
        h.action("exit-set", endpoint, "--exit-scope", rule)

    def status(endpoint=a):
        return h.action("exit-status", endpoint)

    def bind(endpoint, observation, success=True):
        h.action("exit-bind", endpoint, "--expect-observation", json.dumps(observation), success=success)

    assert status()["scope"] == "country" and status().get("anchor") is None
    initial = verify_consensus(h, geo, a)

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


def verify_desktop_binding(h, geo, first_proxy, other_proxy):
    desktop = ("--mode", "desktop")
    # Simulate an existing workspace created before desktop bindings existed.
    legacy_sample = h.action("exit-preview", first_proxy)
    h.action("exit-bind", first_proxy, "--expect-observation", json.dumps(legacy_sample))
    assert h.action("exit-status", first_proxy)["anchor"] == legacy_sample
    unbound = h.action("exit-status", None, *desktop)
    assert unbound["scope"] == "fixed" and unbound.get("anchor") is None

    sample = h.action("exit-preview", first_proxy, *desktop)
    assert h.action("exit-status", None, *desktop) == unbound
    h.action("exit-bind", first_proxy, *desktop, "--expect-observation", json.dumps(sample))
    bound = {"scope": "fixed", "anchor": sample}
    assert h.action("exit-status", None, *desktop) == bound
    assert h.action("exit-status", other_proxy, *desktop) == bound
    h.action("exit-set", other_proxy, *desktop, "--exit-scope", "any", success=False)

    original_ip = geo.ip
    try:
        geo.ip = "93.184.216.39"
        h.action("exit-bind", other_proxy, *desktop, "--expect-observation", json.dumps(sample), success=False)
        assert h.action("exit-status", None, *desktop) == bound
        replacement = h.action("exit-preview", other_proxy, *desktop)
        h.action("exit-bind", other_proxy, *desktop, "--expect-observation", json.dumps(replacement))
        assert h.action("exit-status", first_proxy, *desktop) == {"scope": "fixed", "anchor": replacement}
        assert h.action("exit-status", first_proxy)["anchor"] == legacy_sample
    finally:
        geo.ip = original_ip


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

        # The first failed recheck must close the live stream and block new requests,
        # including when one independent service is still returning a valid address.
        stream_opened.clear()
        g.command(f"({stream} >/dev/null 2>&1; touch /tmp/timeout-stream-ended) & true")
        assert stream_opened.wait(5)
        before_failure = g.cursor
        geo.timeouts = {geo.secondary}
        g.wait("已断开客机网络", 15)
        assert "许可已到期".encode() not in g.buffer[before_failure:g.cursor], g.diagnostics()
        g.command(blocked)
        g.command("for n in 1 2 3 4 5; do test ! -f /tmp/timeout-stream-ended || break; sleep .2; done && test -f /tmp/timeout-stream-ended")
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
        geo.http_errors = {"api.ip.sb"}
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
            verify_geo_cache(h, geo, a, b)
            print("PASS cached geo consensus, live IPv4, IP change, expiry, IANA aliases and 429 backoff", flush=True)
            verify_rules(h, geo, a, b)
            print("PASS independent exit and country consensus, missing or conflicting evidence, scoped anchors, explicit rebind", flush=True)
            verify_desktop_binding(h, geo, a, b)
            print("PASS explicit workspace desktop binding, endpoint independence, stale preview and scope downgrade rejected", flush=True)
            verify_guest(h, geo, live, stream_opened, token)
            print("PASS offline UTC, live same-zone city change, active socket revocation, immediate timeout revocation, restored egress, guest-readiness gate", flush=True)


if __name__ == "__main__":
    main()
