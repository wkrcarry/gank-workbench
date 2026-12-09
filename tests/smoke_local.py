"""Verify snapshot isolation, Claude file tools, persistence and export on a disposable guest."""
import argparse
import json
import os
from pathlib import Path
import secrets
import selectors
import shutil
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
APP = ROOT / "dist/本地工作台.app"


def boot(app, state, script):
    runner = app / "Contents/Helpers/vm-runner"
    args = [str(runner), "--assets", str(app / "Contents/Resources/Linux"), "--state", str(state),
            "--cpus", "2", "--memory-mib", "4096", "--mode", "shell"]
    proc = subprocess.Popen(args, stdin=subprocess.PIPE, stdout=subprocess.PIPE, stderr=subprocess.STDOUT)
    output = bytearray()
    sent = False
    selector = selectors.DefaultSelector()
    try:
        selector.register(proc.stdout, selectors.EVENT_READ)
        deadline = time.monotonic() + 145
        while time.monotonic() < deadline:
            if not selector.select(timeout=1):
                continue
            chunk = os.read(proc.stdout.fileno(), 32768)
            if not chunk:
                break
            output.extend(chunk)
            if not sent and b"[workbench] READY mode=shell" in output:
                # Let the login shell acquire hvc0 before sending its input.
                time.sleep(0.65)
                proc.stdin.write(("sh ./" + script + "; exit\n").encode())
                proc.stdin.flush()
                sent = True
        if proc.poll() is None:
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                raise TimeoutError("VM did not shut down after guest script")
        log = output.decode(errors="replace")
        if proc.returncode or "SMOKE-PASSED" not in log:
            raise RuntimeError(log[-4700:])
        return log
    finally:
        selector.close()
        if proc.poll() is None:
            subprocess.run([str(runner), "stop", "--state", str(state)], timeout=50, check=False)
            try:
                proc.wait(timeout=3)
            except subprocess.TimeoutExpired:
                proc.kill()  # Only this test's disposable VM.
                proc.wait()


def transfer(app, state, action, directory):
    runner = app / "Contents/Helpers/vm-runner"
    result = subprocess.run([runner, action, "--assets", app / "Contents/Resources/Linux", "--state", state,
                             "--source" if action == "import" else "--destination", directory],
                            stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT, timeout=180)
    log = result.stdout.decode(errors="replace")
    if result.returncode:
        raise RuntimeError(log[-4700:])
    return log.splitlines()[-1]


def main():
    p = argparse.ArgumentParser(description=__doc__)
    p.add_argument("--app", type=Path, default=APP)
    app = p.parse_args().app.resolve()
    with tempfile.TemporaryDirectory(prefix="local-workbench-check-") as name:
        base = Path(name)
        state, project = base / "state", base / "project"
        project.mkdir()
        subdirectory = project / "层级"
        subdirectory.mkdir()
        executable = subdirectory / "测试 脚本.sh"
        executable.write_text("#!/bin/sh\nprintf local-snapshot")
        executable.chmod(0o751)
        nonce = secrets.token_hex(12)
        (project / "nonce.txt").write_text(nonce)
        shutil.copy(Path(__file__).with_name("model_probe.py"), project)
        (project / "first.sh").write_text("""set -eu
test -z "$(awk '$1 == "project" {print $2}' /proc/mounts)"
for path in .env .git outside-link hardlink late-file /dev/vdb; do
  test ! -e "$path"
  test ! -L "$path"
done
test "$("./层级/测试 脚本.sh")" = local-snapshot
test "$(id -u)" != 0
test "$(uname -m)" = aarch64
test -z "$(ip route show default)"
claude --version
mkdir -p "$HOME/workspace/history"
git -C "$HOME/workspace/history" init -q
cp nonce.txt "$HOME/workspace/history/record"
git -C "$HOME/workspace/history" add record
git -C "$HOME/workspace/history" -c user.name=Smoke -c user.email=smoke@localhost commit -qm smoke
git -C "$HOME/workspace/history" rev-parse HEAD > commit
python3 model_probe.py &
server=$!
trap 'kill "$server" 2>/dev/null || true' EXIT
sleep 1
ANTHROPIC_BASE_URL=http://127.0.0.1:18083 ANTHROPIC_API_KEY=local-fixture-only CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1 DISABLE_TELEMETRY=1 \
    timeout 65 claude --print --model claude-sonnet-4-6 --tools Read --allowedTools Read -- "Use Read to read $PWD/nonce.txt and report success."
cmp nonce.txt tool-confirmed
sync
echo SMOKE-PASSED
""")
        (project / "second.sh").write_text("""set -eu
test -z "$(awk '$1 == "project" {print $2}' /proc/mounts)"
for path in .env .git outside-link hardlink late-file /dev/vdb; do
  test ! -e "$path"
  test ! -L "$path"
done
cmp "$HOME/workspace/history/record" nonce.txt
test "$(git -C "$HOME/workspace/history" rev-parse HEAD)" = "$(cat commit)"
echo SMOKE-PASSED
""")
        (project / ".env").write_text("excluded")
        (project / ".git").mkdir()
        (project / ".git/config").write_text("excluded")
        outside = base / "outside"
        outside.write_text("outside")
        (project / "outside-link").symlink_to(outside)
        os.link(outside, project / "hardlink")
        transfer(app, state, "import", project)
        (project / "nonce.txt").write_text("host-only change")
        (project / "late-file").touch()
        log = boot(app, state, "first.sh")
        assert not (project / "tool-confirmed").exists() and not (project / "commit").exists()
        boot(app, state, "second.sh")
        destination = base / "exports"
        destination.mkdir()
        first = Path(transfer(app, state, "export", destination))
        second = Path(transfer(app, state, "export", destination))
        assert first != second and first.parent == second.parent == destination
        assert (first / "tool-confirmed").read_text() == nonce
        assert (second / "nonce.txt").read_text() == nonce
        exported_executable = first / executable.relative_to(project)
        assert exported_executable.read_bytes() == executable.read_bytes()
        assert exported_executable.stat().st_mode & 0o777 == 0o700
        assert (project / "nonce.txt").read_text() == "host-only change"
        assert not list(state.glob("transfer-*"))
        version = next(line.strip() for line in log.splitlines() if "(Claude Code)" in line)
        print(json.dumps({"claude": version, "guest": "Linux aarch64", "nonroot": True, "default_route": False,
                          "mock_model_read": True, "project_snapshot_isolated": True, "separate_exports": True,
                          "git_commit_after_cold_boot": (first / "commit").read_text().strip(),
                          "disk_allocated_bytes": (state / "disk.img").stat().st_blocks * 512,
                          "app_allocated_bytes": int(subprocess.check_output(["du", "-sk", app]).split()[0])*1024},
                         ensure_ascii=False, indent=2))


if __name__ == "__main__":
    main()
