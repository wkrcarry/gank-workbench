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
def local_proxy(root):
    fixture = GeoFixture(root / "cert")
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
    command = "as_user python3 /run/seed/check-desktop-proxy.py"
    assert original.count(command) == 1, "Expected the Debian proxy check"
    shutil.copyfile(certificate, assets / "seed/qa-ca.pem")
    script.write_text(original.replace(command, "as_user env SSL_CERT_FILE=/run/seed/qa-ca.pem "
                                       "python3 /run/seed/check-desktop-proxy.py"))


def exercise(runner, source, root):
    state = root / "state"
    assets = root / "DesktopLinux"
    subprocess.run(["cp", "-cR", source, assets], check=True)
    with local_proxy(root) as (endpoint, env, seen, reached_proxy):
        trust_test_proxy(assets, root / "cert/geo.pem")
        with (root / "boot.log").open("w+b") as log:
            proc = subprocess.Popen([runner, "--mode", "desktop", "--clipboard", "off", "--state", state, "--assets", assets,
                                     "--memory-mib", "4096", "--proxy", endpoint],
                                    stdin=subprocess.DEVNULL, stdout=log, stderr=subprocess.STDOUT, env=env)
            try:
                deadline = time.monotonic() + 210
                while proc.poll() is None and time.monotonic() < deadline:
                    if reached_proxy.wait(.5):
                        break
                if not reached_proxy.is_set():
                    log.seek(0)
                    raise RuntimeError("No desktop request reached the test proxy. "
                                       + log.read()[-2500:].decode(errors="replace"))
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
