"""Check real desktop startup traffic with a local proxy; never forward it to the internet."""
import argparse
from contextlib import contextmanager
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import os
from pathlib import Path
import shutil
import subprocess
import tempfile
import threading
import time

from geo_fixture import GeoFixture


@contextmanager
def local_proxy(root, fixture=None):
    fixture = fixture or GeoFixture(root / "cert")
    seen = set()
    reached_proxy = threading.Event()

    class Proxy(BaseHTTPRequestHandler):
        def log_message(self, *_):
            pass

        def do_CONNECT(self):
            if fixture.handle_connect(self, self.path):
                return
            host = self.path.partition(":")[0].lower()
            seen.add(host)
            if any(host == name or host.endswith("." + name)
                   for name in ("claude.ai", "claude.com", "anthropic.com")):
                reached_proxy.set()
            self.send_error(503)

        def do_GET(self):
            if self.path == "http://heartbeat.test/session":
                self.send_response(204)
                self.end_headers()
            else:
                self.send_error(403)

    env = {**os.environ, "WORKBENCH_TEST_GEO_CA": str(fixture.ca),
           "WORKBENCH_TEST_FAST_CHECKS": "1"}
    with ThreadingHTTPServer(("127.0.0.1", 0), Proxy) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        try:
            yield f"127.0.0.1:{server.server_port}", env, seen, reached_proxy
        finally:
            server.shutdown()


def trust_test_proxy(assets, certificate):
    """Trust the fixture for the guest's preflight in this temporary seed only."""
    script = assets / "seed/session.sh"
    original = script.read_text()
    command = "as_user python3 -I /run/seed/check-desktop-exit.py"
    assert original.count(command) == 1, "Expected the Debian proxy check"
    shutil.copyfile(certificate, assets / "seed/qa-ca.pem")
    script.write_text(original.replace(command, "as_user env SSL_CERT_FILE=/run/seed/qa-ca.pem "
                                       "python3 -I /run/seed/check-desktop-exit.py"))


def bind_test_exit(runner, state, assets, endpoint, env):
    args = ["--mode", "desktop", "--state", state, "--assets", assets, "--proxy", endpoint]
    sample = subprocess.check_output([runner, "exit-preview", *args], env=env, timeout=25)
    subprocess.run([runner, "exit-bind", *args, "--expect-observation", sample.decode().strip()],
                   env=env, check=True, timeout=25, stdout=subprocess.DEVNULL)


def install_heartbeat(assets):
    """An ordinary guest request, deliberately outside the diagnostic allowlist."""
    seed = assets / "seed"
    (seed / "qa-heartbeat.py").write_text("""
from http.client import HTTPConnection, HTTPException
import time

while True:
    connection = HTTPConnection("127.0.0.1", 17895, timeout=2)
    try:
        connection.request("GET", "http://heartbeat.test/session")
        passed = connection.getresponse().status == 204
    except (HTTPException, OSError):
        passed = False
    finally:
        connection.close()
    print("QA-HEARTBEAT=" + ("ok" if passed else "blocked"), flush=True)
    time.sleep(.4)
""", encoding="utf-8")
    session = seed / "session.sh"
    script = session.read_text()
    ready = "echo '[workbench] READY mode=desktop'"
    assert script.count(ready) == 1
    session.write_text(script.replace(ready, ready + "\nas_user python3 -I /run/seed/qa-heartbeat.py &"))


def verify_recovery(geo, logfile, proc):
    def wait(text, start, timeout=25):
        marker = text.encode()
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            output = logfile.read_bytes()
            position = output.find(marker, start)
            if position >= 0:
                return position + len(marker)
            if proc.poll() is not None:
                break
            time.sleep(.1)
        raise AssertionError(f"Missing {text!r} in guest recovery sequence: "
                             + logfile.read_bytes()[-3000:].decode(errors="replace"))

    initial = wait("QA-HEARTBEAT=ok", 0, 45)
    geo.http_errors.add(geo.primary)
    blocked = wait("[workbench:network] blocked ", initial)
    denied = wait("QA-HEARTBEAT=blocked", blocked)
    # Restore host checks while only the guest's egress differs. Ordinary requests
    # must stay blocked throughout the probes-only window, even while the host passes.
    geo.guest_ip = "93.184.216.35"
    geo.http_errors.clear()
    checking = wait("[workbench:network] checking", denied)
    rejected = wait("[workbench:network] blocked Debian", checking)
    failed_heartbeat = wait("QA-HEARTBEAT=blocked", rejected)
    denied_output = logfile.read_bytes()[denied:failed_heartbeat]
    assert b"QA-HEARTBEAT=ok" not in denied_output and b"[workbench:network] online" not in denied_output
    geo.guest_ip = None
    online = wait("[workbench:network] online", failed_heartbeat)
    wait("QA-HEARTBEAT=ok", online)
    print("PASS 宿主断网后停止业务请求，客机出口不符时持续阻断，两端一致后恢复", flush=True)


def exercise(runner, source, root):
    state = root / "state"
    assets = root / "DesktopLinux"
    subprocess.run(["cp", "-cR", source, assets], check=True)
    geo = GeoFixture(root / "cert")
    with local_proxy(root, geo) as (endpoint, env, seen, reached_proxy):
        trust_test_proxy(assets, root / "cert/geo.pem")
        install_heartbeat(assets)
        command = [runner, "--mode", "desktop", "--clipboard", "off", "--state", state, "--assets", assets,
                   "--memory-mib", "4096", "--proxy", endpoint]
        unbound = subprocess.run(command, env=env, capture_output=True, timeout=25)
        assert unbound.returncode != 0 and "绑定".encode() in unbound.stderr, unbound.stderr
        assert not (state / "desktop.img").exists() and not reached_proxy.is_set()
        bind_test_exit(runner, state, assets, endpoint, env)
        # The host still sees its bound IP; only the guest sees a different address.
        geo.guest_ip = "93.184.216.35"
        denied = subprocess.run(command, env=env, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                stdin=subprocess.DEVNULL, timeout=210)
        assert denied.returncode != 0 and b"[workbench:error]" in denied.stdout, denied.stdout[-1500:]
        assert ("[workbench] GUEST_IP " + geo.guest_ip).encode() in denied.stdout, denied.stdout[-1500:]
        assert b"[workbench] READY mode=desktop" not in denied.stdout and not reached_proxy.is_set()
        geo.guest_ip = None
        logfile = root / "boot.log"
        with logfile.open("wb") as log:
            proc = subprocess.Popen(command,
                                    stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, env=env)
            try:
                deadline = time.monotonic() + 210
                while proc.poll() is None and time.monotonic() < deadline:
                    if reached_proxy.wait(.5):
                        break
                if not reached_proxy.is_set():
                    raise RuntimeError("No desktop request reached the test proxy. "
                                       + logfile.read_bytes()[-2500:].decode(errors="replace"))
                output = logfile.read_bytes()
                for label in ("BOUND_IP", "GUEST_IP"):
                    assert f"[workbench] {label} {geo.ip}".encode() in output, output[-2000:]
                verify_recovery(geo, logfile, proc)
            finally:
                if proc.poll() is None:
                    try:
                        subprocess.run([runner, "stop", "--state", state], check=True, timeout=55)
                        proc.wait(timeout=10)
                    finally:
                        if proc.poll() is None:
                            proc.terminate()
                            try:
                                proc.wait(timeout=10)
                            except subprocess.TimeoutExpired:
                                proc.kill()
                                proc.wait()
    print("PASS 客机通过本地测试代理请求 " + ", ".join(sorted(seen)))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runner", type=Path, required=True, help="WORKBENCH_TESTING runner and sibling exit-policy")
    parser.add_argument("--assets", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="debian-desktop-network-") as tmp:
        exercise(args.runner.resolve(), args.assets.resolve(), Path(tmp))
