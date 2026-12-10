"""Boot the real Debian desktop from an empty disk, check its window and round-trip a project."""
import argparse
import base64
import json
import os
from pathlib import Path
import secrets
import selectors
import shutil
import socket
import struct
import subprocess
import tempfile
import time
import uuid
import zlib

from smoke_desktop_network import bind_test_exit, local_proxy, trust_test_proxy

DEFAULT_APP = Path(__file__).resolve().parents[1] / "dist" / "Gank 工作台.app"
DEFAULT_TEST_RUNNER = DEFAULT_APP.parents[1] / ".guest-build/privacy-qa/vm-runner"
READY = b"[workbench] READY mode=desktop"
PACKAGE = b"QA-CLAUDE-PACKAGE="
WINDOW = b"QA-CLAUDE-WINDOW="
WINDOW_UID = b"QA-CLAUDE-UID="
HTTPS_HANDLER = b"QA-HTTPS-HANDLER="
CLAUDE_HANDLER = b"QA-CLAUDE-HANDLER="
SCREEN = b"QA-GUEST-PNG="
GROWTH = b"QA-DISK-GROWTH="
REPORT = b"QA-REPORT="

# This runs only inside the disposable VM, after its normal window readiness check.
# GDK reads the guest's X11 screen; no host window or user profile is accessible.
GUEST_PROBE = r"""
echo QA-SHARE-MOUNTED
(
export DISPLAY=:0 XAUTHORITY=/run/workbench.xauth
# The smoke runner explicitly opts out to keep the Mac system clipboard private.
test ! -e /dev/virtio-ports/com.redhat.spice.0 && test ! -e /run/workbench-spice || exit 1
printf 'QA-CLAUDE-PACKAGE=%s\n' "$(dpkg-query -W -f='${Version}' claude-desktop)"
printf 'QA-HTTPS-HANDLER=%s\n' "$(as_user xdg-mime query default x-scheme-handler/https)"
printf 'QA-CLAUDE-HANDLER=%s\n' "$(as_user xdg-mime query default x-scheme-handler/claude)"
for win in $(xprop -root _NET_CLIENT_LIST | grep -oE '0x[0-9a-fA-F]+'); do
    wmclass=$(xprop -id "$win" WM_CLASS 2>/dev/null) || continue
    [ "$wmclass" = 'WM_CLASS(STRING) = "com.anthropic.claude", "com.anthropic.Claude"' ] || continue
    xwininfo -id "$win" | grep -q IsViewable || continue
    pid=$(xprop -id "$win" _NET_WM_PID | awk '{print $NF}')
    case "$pid" in ''|*[!0-9]*) continue ;; esac
    awk '/^Uid:/ { print "QA-CLAUDE-UID=" $2 }' "/proc/$pid/status"
    printf 'QA-CLAUDE-WINDOW=%s %s\n' "$win" "$wmclass"
    break
done
as_user python3 /run/seed/shared_project_probe.py
python3 - <<'GUEST_PY'
import json
import os
from pathlib import Path
import struct
import subprocess
import tempfile
import time

# Reserve guest extents on the disposable root disk to exercise the production
# monitor, without writing gigabytes of payload or touching the host project.
def ext4_blocks():
    with open("/dev/vda", "rb", buffering=0) as disk:
        sb = os.pread(disk.fileno(), 1024, 1024)
    return struct.unpack_from("<I", sb, 4)[0] | struct.unpack_from("<I", sb, 336)[0] << 32


before = os.statvfs("/")
os.sync()
old_blocks = ext4_blocks()
case = json.loads(Path("/run/seed/share-test.json").read_text())
expected_bytes = case["expected_capacity"]
assert old_blocks * before.f_frsize == case["initial_capacity"]
expected_blocks = expected_bytes // before.f_frsize
with tempfile.TemporaryFile(dir="/var/tmp") as pressure:
    if expected_blocks > old_blocks:
        os.posix_fallocate(pressure.fileno(), 0, max(1, before.f_bavail * before.f_frsize - (1 << 30)))
    allocated = os.statvfs("/")
    for _ in range(30):
        after = os.statvfs("/")
        if after.f_blocks > before.f_blocks:
            os.sync()
        if ext4_blocks() >= expected_blocks:
            break
        time.sleep(1)
    print("QA-GROWTH-FREE=", before.f_bavail, allocated.f_bavail, after.f_bavail, before.f_frsize)
    print("QA-EXT4-BLOCKS=", old_blocks, ext4_blocks(), "df", before.f_blocks, after.f_blocks)
    messages = subprocess.run(["dmesg"], capture_output=True, text=True).stdout.splitlines()
    for entry in [line for line in messages if "ext4" in line.lower()][-24:]:
        print("QA-EXT4-KERNEL=", entry)
    print("QA-DISK-INITIAL=" + str(old_blocks * before.f_frsize))
    print("QA-DISK-CAPACITY=" + str(expected_blocks * before.f_frsize))
    print("QA-DISK-GROWTH=" + str((ext4_blocks() - old_blocks) * before.f_frsize))
GUEST_PY
) > /run/qa-probe-results
python3 - <<'GUEST_PY'
import base64
import os
from pathlib import Path
import zlib

# Emit one short frame so a desktop service's simultaneous console output
# cannot separate a field's label and its value.
report = base64.b64encode(zlib.compress(Path("/run/qa-probe-results").read_bytes()))
os.write(1, b"\nQA-REPORT=" + report + b"\n")
GUEST_PY
__SCREENSHOT__
"""
GUEST_SCREENSHOT = r"""
sleep 5
GDK_BACKEND=x11 python3 - <<'GUEST_PY'
import base64
from ctypes import CDLL, CFUNCTYPE, c_char_p, c_int, c_void_p
from tempfile import NamedTemporaryFile

def function(lib, name, result, *args):
    return CFUNCTYPE(result, *args)((name, lib))

gdk = CDLL("libgdk-3.so.0")
pixbuf = CDLL("libgdk_pixbuf-2.0.so.0")
assert function(gdk, "gdk_init_check", c_int, c_void_p, c_void_p)(None, None)
win = function(gdk, "gdk_get_default_root_window", c_void_p)()
width = function(gdk, "gdk_window_get_width", c_int, c_void_p)(win)
height = function(gdk, "gdk_window_get_height", c_int, c_void_p)(win)
grab = function(gdk, "gdk_pixbuf_get_from_window", c_void_p, c_void_p, *[c_int] * 4)
image = grab(win, 0, 0, width, height)
assert image
save = function(pixbuf, "gdk_pixbuf_savev", c_int, c_void_p, c_char_p, c_char_p, *[c_void_p] * 3)
with NamedTemporaryFile(suffix=".png") as output:
    assert save(image, output.name.encode(), b"png", None, None, None)
    print("QA-GUEST-PNG=" + base64.b64encode(output.read()).decode(), flush=True)
GUEST_PY
"""


def with_test_keyring(text):
    # Keep first-run dialogs clear of the X11 surface in disposable UI tests.
    launch = 'gnome-keyring-daemon --start --components=secrets >/dev/null'
    assert text.count(launch) == 1
    unlock = f"printf '%s' '{secrets.token_hex(24)}' | gnome-keyring-daemon --unlock >/dev/null"
    alias = ("gdbus call --session --dest org.freedesktop.secrets --object-path /org/freedesktop/secrets "
             "--method org.freedesktop.Secret.Service.SetAlias default "
             "/org/freedesktop/secrets/collection/login >/dev/null")
    return text.replace(launch, "\n".join((unlock, launch, alias)))


def initialize_test_keyring(seed):
    user_script = seed / "desktop-session.sh"
    user_script.write_text(with_test_keyring(user_script.read_text()))


def test_assets(source, scratch, screenshot):
    assets = scratch / "DesktopLinux"
    subprocess.run(["cp", "-cR", source, assets], check=True)
    candidates = []
    for name in ("desktop-session.sh", "session.sh"):
        script = assets / "seed" / name
        if script.is_file():
            for line in script.read_text().splitlines():
                if READY.decode() in line:
                    candidates.append((script, line))
    if len(candidates) != 1:
        raise RuntimeError("Expected exactly one guest desktop READY announcement")
    script, announce = candidates[0]
    probe = GUEST_PROBE.replace("__SCREENSHOT__", GUEST_SCREENSHOT if screenshot else "")
    script.write_text(script.read_text().replace(announce, probe + "\n" + announce))
    shutil.copy2(Path(__file__).with_name("shared_project_probe.py"), assets / "seed")
    if screenshot:
        initialize_test_keyring(assets / "seed")
    return assets


def checked(command, timeout):
    result = subprocess.run(command, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout)
    if result.returncode:
        raise RuntimeError(result.stdout[-4500:].decode(errors="replace"))
    return result.stdout.decode(errors="replace").strip()


def desktop(runner, state, args, screenshot, env, project=None):
    proc = subprocess.Popen([runner, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, env=env)
    output = bytearray()
    edit_sent = False
    try:
        with selectors.DefaultSelector() as selector:
            selector.register(proc.stdout, selectors.EVENT_READ)
            deadline = time.monotonic() + 240
            found_ready = False
            while time.monotonic() < deadline:
                if project and not edit_sent and b"QA-SHARE-MOUNTED" in output:
                    temp = project / "from-host.tmp"
                    temp.write_text("host live addition: " + project.name)
                    temp.replace(project / "from-host.txt")
                    edit_sent = True
                if not selector.select(.25):
                    continue
                chunk = os.read(proc.stdout.fileno(), 65536)
                if not chunk:
                    break
                previous = len(output)
                output.extend(chunk)
                if READY in output[max(0, previous - len(READY)):]:
                    found_ready = True
                    break
        if not found_ready:
            raise RuntimeError("Claude Desktop did not open\n" + output[-4500:].decode(errors="replace"))
        lines = output.splitlines()
        reports = [line[len(REPORT):] for line in lines if line.startswith(REPORT)]
        assert len(reports) == 1, "Expected exactly one test report from the guest"
        lines.extend(zlib.decompress(base64.b64decode(reports[0], validate=True)).splitlines())
        diagnostics = "\n".join(line.decode(errors="replace")[:700] for line in lines
                                if b"[workbench]" in line or (b"QA-" in line and SCREEN not in line))

        def value(prefix):
            matches = [bytes(line[len(prefix):]).strip() for line in lines if line.startswith(prefix)]
            if len(matches) != 1 or not matches[0]:
                raise RuntimeError("Guest evidence missing: " + prefix.decode() + "\n" + diagnostics)
            return matches[0]

        version, window = value(PACKAGE).decode(), value(WINDOW).decode()
        assert value(b"QA-PROJECT=") == (b"shared" if project else b"revoked")
        growth = int(value(GROWTH))
        expected_capacity = int(value(b"QA-DISK-CAPACITY="))
        initial_capacity = int(value(b"QA-DISK-INITIAL="))
        if initial_capacity + growth != expected_capacity:
            raise AssertionError("Debian ext4 did not complete its planned growth\n" + diagnostics)
        uid = int(value(WINDOW_UID))
        assert uid > 0, "Claude Desktop is running as root"
        https_handler = value(HTTPS_HANDLER).decode()
        assert https_handler == "workbench-browser.desktop", https_handler
        claude_handler = next((line[len(CLAUDE_HANDLER):].decode().strip() for line in lines
                               if line.startswith(CLAUDE_HANDLER)), "")
        if screenshot:
            png = base64.b64decode(value(SCREEN), validate=True)
            if not png.startswith(b"\x89PNG\r\n\x1a\n"):
                raise RuntimeError("Guest screenshot is not a PNG")
            with screenshot.open("xb") as target:
                target.write(png)
        assert checked([runner, "status", "--state", state], 10) == "running"
        checked([runner, "stop", "--state", state], 50)
        if proc.wait(timeout=10):
            raise RuntimeError("The graphical VM did not stop cleanly")
        # Check the detached ext4 superblock, independent of the guest's cache.
        with (state / "desktop.img").open("rb") as disk:
            sb = os.pread(disk.fileno(), 1024, 1024)
            blocks = struct.unpack_from("<I", sb, 4)[0] | struct.unpack_from("<I", sb, 336)[0] << 32
            block_size = 1024 << struct.unpack_from("<I", sb, 24)[0]
        assert blocks * block_size == expected_capacity, "Ext4 capacity did not survive shutdown"
        return version, window, uid, https_handler, claude_handler, growth
    finally:
        if proc.poll() is None:
            try:
                checked([runner, "stop", "--state", state], 50)
                proc.wait(timeout=5)
            except (RuntimeError, subprocess.TimeoutExpired):
                proc.kill()
                proc.wait()
        proc.stdout.close()


def assert_not_started(runner, args, timeout, env=None):
    result = subprocess.run([runner, *args], stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                            stderr=subprocess.STDOUT, timeout=timeout, env=env)
    assert result.returncode != 0, "Unexpected successful desktop session"
    assert READY not in result.stdout and PACKAGE not in result.stdout
    return result.stdout


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--app", type=Path, default=DEFAULT_APP)
    parser.add_argument("--runner", type=Path, default=DEFAULT_TEST_RUNNER,
                        help="Runner compiled with WORKBENCH_TESTING for the local TLS fixture")
    parser.add_argument("--assets", type=Path)
    parser.add_argument("--screenshot", type=Path, help="Write a new PNG of the disposable guest only")
    args = parser.parse_args()
    runner = args.runner.resolve()
    shipped_runner = (args.app / "Contents/Helpers/vm-runner").resolve()
    source = (args.assets or args.app / "Contents/Resources/DesktopLinux").resolve()
    if not all(p.is_file() for p in (runner, shipped_runner, source / "seed/debian-rootfs.tgz")):
        parser.error("Specify a built Debian --app and a WORKBENCH_TESTING --runner")
    if args.screenshot and args.screenshot.exists():
        parser.error("Choose a new screenshot path")
    with tempfile.TemporaryDirectory(prefix="claude-debian-smoke-") as name:
        scratch = Path(name).resolve()
        assets = test_assets(source, scratch, bool(args.screenshot))
        state, project, destination = (scratch / leaf for leaf in ("state", "客户 项目 [$demo]", "exports"))
        colliding = scratch / "工作草稿"
        project.mkdir(mode=0o700)
        colliding.mkdir(mode=0o700)
        destination.mkdir()
        nonce = secrets.token_hex(12)
        (project / "readme.txt").write_text(nonce)
        (project / "readme.txt").chmod(0o600)
        common = ["--mode", "desktop", "--state", state, "--assets", assets,
                  "--cpus", "2", "--memory-mib", "4096"]
        run_args = [*common, "--clipboard", "off"]
        # Recover temporary Finder copies left by a killed runner without
        # following a link out of the workspace or touching other state files.
        state.mkdir(mode=0o700)
        previous = state / ("control-" + str(uuid.uuid4()))
        (previous / "drops").mkdir(parents=True)
        (previous / "drops/temporary-copy").write_bytes(b"previous session")
        (previous / "keep").touch()
        (state / "active").write_text(previous.name)
        assert_not_started(shipped_runner, run_args, 12)
        assert not (previous / "drops").exists() and (previous / "keep").is_file()
        foreign = scratch / "unrelated"
        (foreign / "drops").mkdir(parents=True)
        protected_copy = foreign / "drops/keep"
        protected_copy.touch()
        link = state / ("control-" + str(uuid.uuid4()))
        link.symlink_to(foreign, target_is_directory=True)
        (state / "active").write_text(link.name)
        assert_not_started(shipped_runner, run_args, 12)
        assert protected_copy.is_file()
        with socket.socket() as closed:
            closed.bind(("127.0.0.1", 0))
            assert_not_started(shipped_runner, [*run_args, "--proxy", f"127.0.0.1:{closed.getsockname()[1]}"], 30)
        assert not (state / "desktop.img").exists(), "VM disk created before proxy preflight"

        checked([shipped_runner, "import", *common, "--source", project], 300)
        outside = scratch / "outside.txt"
        outside_content = secrets.token_hex(12)
        outside.write_text(outside_content)
        os.link(outside, project / "linked-file.txt")
        for folder in (project, colliding):
            (folder / "readme.txt").write_text("host-only change: " + folder.name)
            (folder / "outside-relative").symlink_to("../outside.txt")
            (folder / "outside-absolute").symlink_to(outside)
            (folder / "delete-me.txt").touch()
        shot = scratch / "guest.png" if args.screenshot else None
        config = assets / "seed/share-test.json"

        def set_case(name, initial, expected, read_only=False):
            config.write_text(json.dumps({"name": name, "legacy": nonce, "first_name": project.name,
                                          "read_only": read_only,
                                          "collision_name": colliding.name, "initial_capacity": initial,
                                          "expected_capacity": expected}))

        set_case(project.name, 1_220_703 * 4096, 6 << 30, read_only=True)
        with local_proxy(scratch) as (endpoint, env, _, reached_proxy):
            online = [*run_args, "--proxy", endpoint]
            bind_test_exit(runner, state, assets, endpoint, env)
            invalid = assert_not_started(runner, [*online, "--project", state], 20, env)
            assert "目录".encode() in invalid, invalid[-1500:]
            replaced = assert_not_started(runner, [*online, "--project", project,
                                                   "--project-id", "previous-folder-identity"], 20, env)
            assert "重新选择".encode() in replaced, replaced[-1500:]
            # Host preflight trusts the test CA. The guest initially trusts
            # only Debian's real CA bundle and must stop before launching Claude.
            denied = assert_not_started(runner, online, 150, env)
            assert b"[workbench:error]" in denied and b"GUEST_IP " not in denied, denied[-2000:]
            assert not reached_proxy.is_set(), "Claude attempted network before guest preflight passed"
            trust_test_proxy(assets, scratch / "cert/geo.pem")
            version, window, uid, https_handler, claude_handler, shared_growth = desktop(
                runner, state, [*online, "--project", project], shot, env, project)
            assert reached_proxy.wait(10), "Claude did not use the local proxy"
            assert (project / "readme.txt").read_text() == "host-only change: " + project.name
            assert (project / "delete-me.txt").exists() and not (project / "created.txt").exists()
            assert (project / "linked-file.txt").samefile(outside) and outside.read_text() == outside_content
            set_case(colliding.name, 6 << 30, 6 << 30)
            desktop(runner, state, [*online, "--project", colliding, "--project-access", "rw"], None, env, colliding)
            assert (colliding / "readme.txt").read_text() == "guest changed existing file"
            assert (colliding / "from-guest.txt").read_text() == nonce
            assert not (colliding / "delete-me.txt").exists()
            set_case(None, 6 << 30, 8 << 30)
            *_, revoked_growth = desktop(runner, state, online, None, env)
        export = Path(checked([runner, "export", *common, "--destination", destination], 240).splitlines()[-1])
        assert export.parent.samefile(destination), (export, destination)
        assert (export / "readme.txt").read_text() == nonce + " · 从副本编辑"
        assert (export / "副本新增.txt").read_text() == nonce and not (project / "副本新增.txt").exists()
        assert (project / "readme.txt").read_text() == "host-only change: " + project.name
        assert not (state / "disk.img").exists()
        disk = (state / "desktop.img").stat()
        assert disk.st_size > 5_000_000_000
        assert disk.st_blocks * 512 < disk.st_size, "Debian backing disk lost sparseness"
        if args.screenshot:
            with shot.open("rb") as image, args.screenshot.open("xb") as target:
                shutil.copyfileobj(image, target)
        print(json.dumps({"desktop_package_version": version, "visible_x11_window": window,
                          "desktop_uid": uid,
                          "ready": READY.decode(), "project_round_trip": True,
                          "working_copy_edits_persisted_and_exported": True,
                          "default_read_only": True, "outside_hardlink_writes_blocked": True,
                          "single_folder_read_write": True, "outside_symlinks_blocked": True,
                          "original_folder_name": project.name, "live_host_addition_visible": True,
                          "switched_share_removed": True, "name_collision_preserved": True,
                          "share_revoked": True, "proxy_required": True, "guest_proxy_required": True,
                          "disk_growth_deltas_bytes": [shared_growth, revoked_growth],
                          "guest_https_handler": https_handler, "guest_claude_handler": claude_handler,
                          "desktop_disk_allocated_bytes": disk.st_blocks * 512,
                          "desktop_disk_capacity_bytes": disk.st_size,
                          "screenshot": str(args.screenshot) if args.screenshot else None}, ensure_ascii=False))


if __name__ == "__main__":
    main()
