"""Boot a disposable VM and exercise its real OAuth browser against a local HTTPS fixture.

Pass a WORKBENCH_TESTING runner. All CONNECT requests terminate locally. The
ephemeral test trust store is installed in a copy of the seed and disappears
with the test. No external account, project, or host browser is used.
"""
import argparse
import base64
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
import json
import os
from pathlib import Path
import queue
import secrets
import shutil
import socket
import ssl
import subprocess
import tempfile
import threading
import time
from urllib.parse import parse_qs, urlsplit

from geo_fixture import GeoFixture


def rpc(state, **request):
    location = (state / "browser.endpoint").read_text()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as sock:
        sock.settimeout(10)
        sock.connect(location)
        sock.sendall(json.dumps(request).encode() + b"\n")
        return json.loads(sock.makefile("rb").readline(4 * 1024 * 1024))


def provision_seed(assets, root):
    subprocess.run(["cp", "-cR", str(assets), str(root / "Linux")], check=True)
    seed = root / "Linux" / "seed"
    # Chromium on Linux uses an NSS certificate database for local trust.
    db = seed / "fixture-nss"
    db.mkdir()
    for name in ["root", "server"]:
        cfg = root / (name + ".cnf")
        cfg.write_text("[req]\nprompt=no\ndistinguished_name=dn\nx509_extensions=ext\n[dn]\nCN=" +
                       ("Workbench synthetic auth CA" if name == "root" else "claude.ai") +
                       "\n[ext]\n" + ("basicConstraints=critical,CA:TRUE\nkeyUsage=keyCertSign,cRLSign\n"
                       if name == "root" else "basicConstraints=critical,CA:FALSE\n"
                       "subjectAltName=DNS:claude.ai\nkeyUsage=digitalSignature,keyEncipherment\n"
                       "extendedKeyUsage=serverAuth\n"))
        command = ["openssl", "req", "-nodes", "-newkey", "rsa:2048", "-keyout", str(root / (name + ".key")),
                   "-config", str(cfg)]
        if name == "root":
            command += ["-x509", "-days", "1", "-out", str(root / "root.pem")]
        else:
            command += ["-out", str(root / "server.csr")]
        subprocess.run(command, check=True, capture_output=True)
    subprocess.run(["openssl", "x509", "-req", "-in", str(root / "server.csr"), "-CA", str(root / "root.pem"),
                    "-CAkey", str(root / "root.key"), "-set_serial", "17896", "-days", "1",
                    "-extfile", str(root / "server.cnf"), "-extensions", "ext",
                    "-out", str(root / "server.pem")], check=True, capture_output=True)
    shutil.copyfile(root / "root.pem", seed / "test-root.crt")
    for args in [["-N", "--empty-password"], ["-A", "-n", "Local auth fixture", "-t", "C,,", "-i", str(root / "root.pem")]]:
        subprocess.run(["certutil", "-d", "sql:" + str(db)] + args, check=True, capture_output=True)
    session = seed / "session.sh"
    script = session.read_text()
    marker = "  su -s /bin/sh wb-auth -c "
    assert script.count(marker) == 1
    session.write_text(script.replace(marker, """  mkdir -p /run/workbench-browser/.pki /run/workbench-browser/.local/share/pki
  cp -R /run/seed/fixture-nss /run/workbench-browser/.pki/nssdb
  cp -R /run/seed/fixture-nss /run/workbench-browser/.local/share/pki/nssdb
  chown -R wb-auth:wb-auth /run/workbench-browser/.pki /run/workbench-browser/.local
  mkdir -p /usr/local/share/ca-certificates
  cp /run/seed/test-root.crt /usr/local/share/ca-certificates/fixture.crt
  update-ca-certificates
""" + marker))
    (seed / "browser-smoke.py").write_text("""import http.server, os, subprocess, sys
class Callback(http.server.BaseHTTPRequestHandler):
    def do_GET(self):
        assert self.path == "/callback?code=synthetic-only"
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b"<h1>Authorized locally</h1>")
        print("CALLBACK-REACHED", flush=True)
    def log_message(self, *args): pass
assert not subprocess.check_output(["ip","route","show","default"]).strip()
server = http.server.HTTPServer(("127.0.0.1",32581),Callback)
url = "https://claude.ai/oauth/authorize?state=synthetic-only"
subprocess.run([os.environ["BROWSER"],url],check=True)
if len(sys.argv) > 1:
    # If the upstream could be bypassed, a fresh attempt could reach the callback.
    server.timeout = 4
    server.handle_request()
    print("OFFLINE-ATTEMPT-FINISHED", flush=True)
else:
    print("PAGE-OPENED",flush=True)
    server.handle_request()
""")
    return root / "Linux"


def verify(args, root):
    assets = provision_seed(args.assets.resolve(), root)
    geo = GeoFixture(root / "geo")
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(root / "server.pem", root / "server.key")
    opener_returned = threading.Event()
    confirmed = threading.Event()
    visited = threading.Event()
    phrase = "wb-" + secrets.token_hex(6)

    class Proxy(BaseHTTPRequestHandler):
        def log_message(self, *_): pass

        def do_CONNECT(self):
            if geo.handle_connect(self, self.path):
                return
            if self.path != "claude.ai:443":
                self.send_error(502)
                return
            self.send_response_only(200)
            self.end_headers()
            self.wfile.flush()
            self.close_connection = True
            try:
                with context.wrap_socket(self.connection, server_side=True) as client:
                    client.settimeout(6)
                    data = client.makefile("rb").readline(8192).split()
                    target = urlsplit(data[1].decode())
                    status = b"200 OK"
                    headers = b""
                    body = b""
                    if target.path == "/oauth/authorize":
                        # The guest opener must return before a slow upstream response.
                        if not opener_returned.wait(12):
                            return
                        body = (b'<meta charset="utf-8"><form action="/confirm"><input name="q" '
                                b'style="position:absolute;left:20px;top:20px;width:300px;height:50px">'
                                b'<button style="position:absolute;top:100px">Submit</button></form>'
                                b'<div style="position:absolute;top:128px;left:512px;width:64px;height:64px;background:#0645ee"></div>')
                    elif target.path == "/confirm" and parse_qs(target.query).get("q") == [phrase]:
                        confirmed.set()
                        status = b"302 Found"
                        headers = b"Location: http://127.0.0.1:32581/callback?code=synthetic-only\r\n"
                    client.sendall(b"HTTP/1.1 " + status + b"\r\nContent-Type: text/html\r\n" + headers
                                   + b"Cache-Control: no-store\r\nConnection: close\r\nContent-Length: "
                                   + str(len(body)).encode() + b"\r\n\r\n" + body)
                    if target.path == "/oauth/authorize":
                        visited.set()
            except (OSError, IndexError):
                pass

    proxy = ThreadingHTTPServer(("127.0.0.1", 0), Proxy)
    thread = threading.Thread(target=proxy.serve_forever, daemon=True)
    thread.start()
    state = root / "state"
    if args.prepared_disk:
        state.mkdir(mode=0o700)
        subprocess.run(["cp", "-c", str(args.prepared_disk), str(state / "disk.img")], check=True)
    runner = str(args.runner.resolve())
    command = [runner, "--assets", str(assets), "--state", str(state), "--memory-mib", "3072", "--mode", "shell",
               "--proxy", "http://127.0.0.1:" + str(proxy.server_port)]
    proc = subprocess.Popen(command, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                            env=dict(os.environ, WORKBENCH_TEST_GEO_CA=str(geo.ca)))
    lines = queue.Queue()
    log = []
    def read():
        for line in proc.stdout:
            log.append(line.decode(errors="replace").rstrip())
            lines.put(log[-1])
        lines.put(None)
    threading.Thread(target=read, daemon=True).start()

    def wait_line(marker, timeout=120):
        end = time.monotonic() + timeout
        while time.monotonic() < end:
            try: line = lines.get(timeout=min(1, end-time.monotonic()))
            except queue.Empty: continue
            if line is None: break
            if marker in line: return
        raise RuntimeError(f"Missing {marker}\n" + "\n".join(log[-25:]))

    def command_line(value):
        proc.stdin.write((value + "\n").encode())
        proc.stdin.flush()

    try:
        wait_line("[workbench] READY mode=shell", 170)
        time.sleep(.7)
        command_line("python3 -u /run/seed/browser-smoke.py")
        wait_line("PAGE-OPENED", 35)
        opener_returned.set()
        assert visited.wait(8), "Browser did not fetch the synthetic HTTPS authorization page"
        end = time.monotonic() + 12
        while True:
            frame = rpc(state, op="frame")
            if frame.get("ok") and frame["origin"] == "https://claude.ai":
                break
            if time.monotonic() >= end:
                break
            time.sleep(.35)
        assert frame.get("ok") and frame["origin"] == "https://claude.ai", str(frame.get("error"))
        assert (frame["width"], frame["height"]) == (1024, 720)
        assert base64.b64decode(frame["image"], validate=True).startswith(b"\xff\xd8")
        if args.native_probe:
            subprocess.run([str(args.native_probe.resolve()), str(state), "75", "43", phrase], check=True)
        else:
            for event in [dict(op="click", x=75, y=43), dict(op="text", text=phrase), dict(op="key", key="Enter")]:
                assert rpc(state, **event)["ok"]
        assert confirmed.wait(8), "Synthetic form value did not reach the local HTTPS fixture"
        wait_line("CALLBACK-REACHED", 15)
        assert rpc(state, op="close")["ok"]
        assert not rpc(state, op="frame")["ok"]
        proxy.shutdown()
        proxy.server_close()
        command_line("python3 -u /run/seed/browser-smoke.py offline")
        wait_line("OFFLINE-ATTEMPT-FINISHED", 25)
        assert len([line for line in log if line.strip().endswith("CALLBACK-REACHED")]) == 1
        command_line("""python3 -c 'from urllib.request import urlopen; urlopen("https://claude.ai/oauth/authorize", timeout=5)' >/dev/null 2>&1 || echo UPSTREAM-'OFFLINE'""")
        wait_line("UPSTREAM-OFFLINE", 13)
        command_line("exit")
        assert proc.wait(timeout=20) == 0
        assert geo.requests
        print(json.dumps(dict(browser="Chromium in Linux VM", screen="1024x720 JPEG", native_surface=bool(args.native_probe),
                              guest_https_form=True, guest_loopback_callback=True, closed=True, offline=True)))
    finally:
        proxy.shutdown()
        proxy.server_close()
        if proc.poll() is None:
            subprocess.run([runner, "stop", "--state", str(state)], timeout=45, check=False)
            proc.wait(timeout=12)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--runner", type=Path, required=True)
    parser.add_argument("--assets", type=Path, required=True)
    parser.add_argument("--native-probe", type=Path)
    parser.add_argument("--prepared-disk", type=Path, help="clone a stopped disposable fixture disk")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="workbench-browser-test-") as directory:
        verify(args, Path(directory))
