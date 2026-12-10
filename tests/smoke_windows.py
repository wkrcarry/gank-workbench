"""Exercise the packaged runtime on a temporary Windows workspace. No account needed."""
import argparse
import base64
from contextlib import contextmanager, nullcontext
import os
from pathlib import Path
import queue
import shlex
import tempfile
import threading
import time
import sys
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Windows"))
import runtime
import store
import network
from clipboard_sync import ClipboardChannel, ClipboardSync
from desktop_drop import DesktopDrop
from smoke_desktop import with_test_keyring
from smoke_desktop_network import local_proxy


@contextmanager
def fixture_proxy(root, fixture=None):
    with local_proxy(root, fixture) as (address, _, _, _):
        pem = (root / "cert/geo.pem").read_bytes()
        invoke, write_iso = network.helper_reply, runtime.iso

        def test_request(helper, request):
            if request["operation"] in ("measure", "locate"):
                request = dict(request, fixture={"ca": pem.decode("ascii")})
            return invoke(helper, request)

        def test_iso(output, files, label):
            # Trust this CA only in the disposable guest's HTTPS preflight.
            needle = b'python3 "$media/check-desktop-exit.py"'
            assert files["launch.sh"].count(needle) == 1
            files = {**files, "qa-ca.pem": pem, "launch.sh": files["launch.sh"].replace(
                needle, b'env SSL_CERT_FILE=/run/workbench/qa-ca.pem ' + needle)}
            write_iso(output, files, label)

        with patch.object(network, "helper_reply", test_request), patch.object(runtime, "iso", test_iso):
            yield "http://" + address


@contextmanager
def panel_test_media():
    write_iso = runtime.iso
    def test_iso(output, files, label):
        files = {**files, "panel_guest_probe.py": Path(__file__).with_name("panel_guest_probe.py"),
                 "session.sh": with_test_keyring(files["session.sh"].decode("utf-8")).encode("utf-8")}
        write_iso(output, files, label)

    with patch.object(runtime, "iso", test_iso):
        yield


def browser_callback(vm):
    code = """
from http.server import BaseHTTPRequestHandler, HTTPServer
import subprocess
class Callback(BaseHTTPRequestHandler):
    def do_GET(self):
        self.send_response(200)
        self.end_headers()
        self.wfile.write(b'Windows guest browser check')
        self.server.seen = self.path == '/workbench-callback'
server = HTTPServer(('127.0.0.1', 0), Callback)
server.timeout = 130
server.seen = False
subprocess.Popen(['xdg-open', 'http://127.0.0.1:%d/workbench-callback' % server.server_port],
                 stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, start_new_session=True)
server.handle_request()
assert server.seen
"""
    vm.command("uid=$(id -u sandbox); runuser -u sandbox -- env HOME=/home/sandbox "
               "XDG_RUNTIME_DIR=/run/user/$uid DISPLAY=:0 WORKBENCH_MODE=desktop "
               "BROWSER=/usr/local/bin/workbench-browser python3 -c " + shlex.quote(code), timeout=150)


def disk_growth(vm):
    # Only runs on the disposable integration-test disk. Ext4 reservation triggers low space.
    before = int(vm.command("blockdev --getsize64 /dev/vda"))
    vm.command("set -eu; set -- $(stat -f -c '%a %S' /); n=$(($1 * $2 - 1258291200)); "
               "if [ $n -gt 0 ]; then fallocate -l $n /var/tmp/workbench-growth-check; fi")
    try:
        vm.grow()
        after = int(vm.command("blockdev --getsize64 /dev/vda"))
        assert after >= before + 2 * (1 << 30)
        assert int(vm.command("stat -f -c '%a' /")) * 4096 > 2 * (1 << 30)
    finally:
        vm.command("rm -f /var/tmp/workbench-growth-check")


def check(session, target=None):
    errors = queue.Queue()
    def worker():
        try:
            session.run()
        except BaseException as e:
            for name in ("runner.log", "boot.log"):
                path = session.directory / name
                if path.is_file():
                    print(name, path.read_bytes()[-4000:].decode(errors="replace"), flush=True)
            errors.put(e)
    thread = threading.Thread(target=worker)
    thread.start()
    try:
        if target:
            deadline = time.monotonic() + 600
            while thread.is_alive() and time.monotonic() < deadline:
                if target.wait(1):
                    break
            if not errors.empty():
                raise errors.get()
            if not target.is_set():
                raise RuntimeError("客机未显示应用窗口")
            yield session
        else:
            yield session
    finally:
        if target:
            session.stop()
        thread.join(600)
        if thread.is_alive():
            session.stop()
            raise TimeoutError("VM smoke timed out")
        if not errors.empty():
            raise errors.get()


def main():
    smoke = contextmanager(check)
    parser = argparse.ArgumentParser()
    parser.add_argument("--proxy", help="HTTP CONNECT endpoint for the desktop test")
    parser.add_argument("--mode", choices=("all", "cli", "desktop"), default="all")
    args = parser.parse_args()
    scratch = Path(__file__).resolve().parents[1] / ".guest-build"
    scratch.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="gank-windows-test-", dir=scratch) as tmp:
        root = Path(tmp)
        store.DATA = root / "storage"
        project = root / "演示项目"
        project.mkdir()
        (project / ".from-host").write_text("hello", encoding="utf-8")
        spec = store.new()
        ready = threading.Event()
        def report(message):
            print(message, flush=True)
            if message.endswith("已就绪。"):
                ready.set()
        def session(mode, **opts):
            ready.clear()
            return runtime.Session(spec, mode, report, lambda: None, headless=True, **opts)

        if args.mode in ("cli", "all"):
            with smoke(session("import", folder=project)):
                pass
            with smoke(session("claude"), ready) as vm:
                assert vm.command("ls /sys/class/net").strip() == b"lo"
                assert vm.command("cat \"$(cat /run/wb-project)/.from-host\"") == b"hello"
                assert b"2.1.332" in vm.command("runuser -u sandbox -- /usr/local/bin/claude --version", timeout=90)
                vm.command("runuser -u sandbox -- touch \"$(cat /run/wb-project)/.from-cli\"")
            with smoke(session("export", folder=root)):
                pass
            assert next(root.glob("工作区导出-*/.from-cli")).is_file()
            print("CLI window, offline isolation, persistent disk and project copy passed.", flush=True)
        if args.mode in ("desktop", "all"):
            proxy_context = nullcontext(args.proxy) if args.proxy else fixture_proxy(root)
            with proxy_context as address, panel_test_media():
                sample = network.observe(runtime.RUNTIME / "exit-policy.exe", address, "fixed")
                spec.update(proxy=address, project=store.grant(project, "rw"), desktopRule={"scope":"fixed", "anchor":sample})
                with smoke(session("desktop"), ready) as vm:
                    desktop_checks(vm, project)
            print("Desktop window, guest browser callback, online disk growth, live project and proxy revocation passed.", flush=True)


def desktop_checks(vm, project):
    report = vm.command("runuser -u sandbox -- env HOME=/home/sandbox DISPLAY=:0 WORKBENCH_TEST_TIMEOUT_SCALE=4 "
                        "timeout 420 python3 /run/workbench/panel_guest_probe.py", timeout=435)
    assert report.strip() == b"QA-PANEL=restore,reopen", report
    print("Taskbar restored the original Claude window and the launcher reopened Claude after closing it.", flush=True)
    assert vm.command("ls /sys/class/net").strip() == b"lo"
    share = "'/mnt/host-project/演示项目'"
    assert vm.command("runuser -u sandbox -- cat " + share + "/.from-host") == b"hello"
    vm.command("runuser -u sandbox -- touch " + share + "/.from-desktop")
    assert (project / ".from-desktop").is_file()
    vm.command("runuser -u sandbox -- rm " + share + "/.from-desktop")
    assert not (project / ".from-desktop").exists()
    clipboard_checks(vm)
    drop_checks(vm, project.parent)
    browser_callback(vm)
    disk_growth(vm)
    fetch = "bash /run/workbench/launch.sh check-exit"
    vm.command(fetch)
    vm.gate.revoke()
    try:
        vm.command(fetch)
    except RuntimeError:
        pass
    else:
        raise AssertionError("revoked proxy still passed traffic")


def clipboard_checks(vm):
    # Drive the production channel against X11 using a private in-memory Windows clipboard.
    class Host:
        seq, value = 1, ("text", "Windows 文字".encode())
        def sequence(self):
            return self.seq
        def read(self):
            return self.value
        def write(self, kind, data, allowed):
            assert allowed()
            self.value = kind, data
            self.seq += 1
            return True
    host = Host()
    focused = True
    sync = ClipboardSync(vm, host, lambda: 1 if focused else None)
    xclip = "runuser -u sandbox -- env DISPLAY=:0 /usr/local/lib/workbench/xclip -selection clipboard"
    png = base64.b64decode("iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mP8/x8AAwMCAO+a7ioAAAAASUVORK5CYII=")
    with vm.channel("runuser -u sandbox -- env DISPLAY=:0 python3 /run/workbench/guest-clipboard.py") as ch:
        guest = ClipboardChannel(ch)
        for kind, fmt, initial, changed in (("text", "UTF8_STRING", host.value[1], "客机文字".encode()),
                                           ("png", "image/png", png, png)):
            host.value = (kind, initial)
            host.seq += 1
            sync.tick(guest)
            assert vm.command(f"{xclip} -o -t {fmt}") == initial
            vm.command(f"echo {base64.b64encode(changed).decode()} | base64 -d | {xclip} -i -t {fmt} >/dev/null 2>&1")
            focused = False
            before = host.seq
            sync.tick(guest)
            assert host.seq == before
            focused = True
            sync.tick(guest)
            assert host.seq > before and host.value == (kind, changed)
    print("Desktop clipboard: text, PNG, both directions and pause passed.", flush=True)


def drop_checks(vm, scratch):
    probe = Path(__file__).with_name("drop_guest_probe.py").read_bytes()
    cmd = ("runuser -u sandbox -- env HOME=/home/sandbox DISPLAY=:0 WORKBENCH_TEST_TIMEOUT_SCALE=4 "
           "python3 - /run/workbench/desktop-drop.py")
    with vm.channel(cmd) as ch:
        ch.settimeout(240)
        ch.sendall(probe)
        ch.shutdown_write()
        requests = []
        for line in ch.makefile("rb"):
            if not line.startswith(b"QA-DROP-REQUEST="):
                continue
            kind, batch_id, x, y = line.decode().strip().split("=", 1)[1].split(",")
            paths = []
            names = ["资料 #1.txt"] * 2 if kind == "duplicate" else ["附件.pdf"]
            for i, name in enumerate(names):
                path = scratch / batch_id / str(i) / name
                path.parent.mkdir(parents=True)
                path.write_text(f"contents-{i}", encoding="utf8")
                paths.append(path)
            with DesktopDrop(paths) as batch:
                batch.id = batch_id
                result = batch.send(vm, (float(x), float(y)), lambda: kind == "duplicate")
                assert result == ("ACCEPTED" if kind == "duplicate" else "SAVED"), (kind, result)
            requests.append(kind)
        vm.status(ch)
        assert requests == ["duplicate", "single", "occupied"]
    print("Explorer drop: actual X11/Chromium attachment, duplicate names and latest folder passed.", flush=True)


if __name__ == "__main__":
    main()
