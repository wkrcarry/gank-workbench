#!/usr/bin/env python3
"""Build a Debian arm64 rootfs with Claude Desktop in a disposable offline Apple VM.

Only the host downloads from the Debian and Anthropic repositories. apt inside
the VM verifies their signatures and packages, resolves dependencies and runs
the maintainer scripts on ext4, preserving Linux permissions. No Docker or sudo.
"""
import argparse
from concurrent.futures import ThreadPoolExecutor
import fcntl
import gzip
import hashlib
import json
import lzma
import os
from pathlib import Path
import re
import runpy
import shlex
import shutil
import stat
import subprocess
import tempfile
from urllib.parse import unquote
from urllib.request import urlopen

ROOT = Path(__file__).resolve().parents[1]
BUILD = ROOT / ".guest-build"
OUTPUT = BUILD / "debian/debian-rootfs.tgz"
CLAUDE_VERSION = "18.35363.2"
CLAUDE_SHA = "78c94bee0a4a305dccc7eaef58f746c52f2d3db9631105e335d509a6973915c9"
CLAUDE_KEY = "31DDDE24DDFAB679F42D7BD2BAA929FF1A7ECACE"
# arm64v8 Debian trixie-slim, debuerreotype/docker-debian-artifacts
# dist-arm64v8 commit 657d5664bd8e7d6833fa48225b8110774cc17666.
DEBIAN_LAYER = "48fb00926fe468d83ca04ee6775f36350d17e0f328dfcb03aadb5de0c52ae3f6"
SNAPSHOT = "20261208T120000Z"
SNAPSHOT_INFO = {
    "debian": ("bfacad4ca61899ce20d4a0d439f29339f66541561b67506364efb88e27dee870",
               "5b9a010e6730e4019e90fcb81c92ad59f061955890d691b7d111637d3f8d3dab"),
    "debian-security": ("dbb1a48e053e3a0cbea933650951a01e1fc9e2854167cffcdb196afd161a7d88",
                        "de4d2e75e0695f1c3d81d394af16734511f1bbd60dcd29b1ad66598e58f593e1"),
}
REPOS = {
    "debian": ("https://deb.debian.org/debian", "trixie"),
    "debian-security": ("https://deb.debian.org/debian-security", "trixie-security"),
    "anthropic": ("https://downloads.claude.ai/claude-desktop/apt/stable", "stable"),
}


def digest(path):
    with path.open("rb") as stream:
        return hashlib.file_digest(stream, "sha256").hexdigest()


def download(url, dest, expected=None, headers=()):
    if expected and dest.is_file() and digest(dest) == expected:
        return
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=dest.parent, delete=False) as fh:
        temp = Path(fh.name)
    try:
        cmd = ["/usr/bin/curl", "-q", "--fail", "--silent", "--show-error", "--location",
               "--retry", "3", "--connect-timeout", "12", "--max-time", "360"]
        for header in headers:
            cmd += ["--header", header]
        subprocess.run(cmd + ["-o", temp, url], check=True)
        if expected and digest(temp) != expected:
            raise ValueError(f"Checksum mismatch: {dest.name}")
        temp.chmod(0o644)
        temp.replace(dest)
    finally:
        temp.unlink(missing_ok=True)


def fetch_desktop(url, dest, expected):
    if dest.is_file() and digest(dest) == expected:
        return
    # The official object supports HTTP range requests. Short transfers avoid
    # repeatedly downloading the whole desktop package on slow connections.
    size = 187_960_032
    chunk = 4 * 1024**2
    dest.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(dir=dest.parent) as work:
        work = Path(work)

        def part(start):
            end = min(size, start + chunk) - 1
            piece = work / str(start)
            code = subprocess.check_output([
                "/usr/bin/curl", "-q", "--http1.1", "-fsSL", "--retry", "3", "--retry-all-errors", "--connect-timeout", "12",
                "--max-time", "180", "--range", f"{start}-{end}", "--output", piece,
                "--write-out", "%{http_code}", url + f"?range={start}-{end}",
            ], text=True)
            if code != "206" or piece.stat().st_size != end - start + 1:
                raise ValueError("Unexpected Claude Desktop range response")
            return piece

        with ThreadPoolExecutor(max_workers=8) as pool, (work / "desktop.deb").open("wb") as output:
            for piece in pool.map(part, range(0, size, chunk)):
                with piece.open("rb") as src:
                    shutil.copyfileobj(src, output)
                piece.unlink()
        complete = work / "desktop.deb"
        if digest(complete) != expected:
            raise ValueError("Official Claude Desktop checksum mismatch")
        complete.replace(dest)


def stage(src, dest):
    dest.parent.mkdir(parents=True, exist_ok=True)
    try:
        os.link(src, dest)
    except OSError:
        shutil.copyfile(src, dest)


def preload(cache, seed, keyhome):
    base = cache / "base.tgz"
    if not base.is_file() or digest(base) != DEBIAN_LAYER:
        with urlopen("https://auth.docker.io/token?service=registry.docker.io&scope=repository:library/debian:pull",
                     timeout=20) as response:
            token = json.load(response)["token"]
        download("https://registry-1.docker.io/v2/library/debian/blobs/sha256:" + DEBIAN_LAYER, base,
                 DEBIAN_LAYER, ["Authorization: Bearer " + token])
    stage(base, seed / "base.tgz")
    key = cache / "claude-key.asc"
    download("https://downloads.claude.ai/claude-desktop/key.asc", key)
    common = ["gpg", "--batch", "--homedir", keyhome]
    keys = subprocess.check_output(common + ["--show-keys", "--with-colons", key], text=True)
    fingerprints = re.findall(r"^fpr:::::::::([0-9A-F]+):", keys, re.MULTILINE)
    if fingerprints != [CLAUDE_KEY]:
        raise ValueError("Unexpected Claude Desktop repository signing key")
    stage(key, seed / "claude-key.asc")
    jobs = []
    for name, (_, suite) in REPOS.items():
        files = (["Release", "Release.gpg", "main/binary-arm64/Packages.gz"] if name == "anthropic"
                 else ["InRelease", "main/binary-arm64/Packages.xz"])
        for filename in files:
            jobs.append((name, f"dists/{suite}/{filename}"))

    def index(job):
        name, relative = job
        path = cache / name / relative
        if name == "anthropic":
            archived = ROOT / "Resources/Debian/apt-snapshot" / relative
            stage(archived, seed / "mirror" / name / relative)
        else:
            origin = f"https://snapshot.debian.org/archive/{name}/{SNAPSHOT}/"
            pin = SNAPSHOT_INFO[name][0 if relative.endswith("/InRelease") else 1]
            download(origin + relative, path, pin)
            stage(path, seed / "mirror" / name / relative)
    with ThreadPoolExecutor(max_workers=6) as pool:
        list(pool.map(index, jobs))

    hashes = {}
    for name, (_, suite) in REPOS.items():
        packages = seed / "mirror" / name / "dists" / suite / "main/binary-arm64"
        file, opener = ((packages / "Packages.gz", gzip.open) if name == "anthropic"
                        else (packages / "Packages.xz", lzma.open))
        with opener(file, "rt") as stream:
            for record in stream.read().split("\n\n"):
                filename = re.search(r"^Filename: (.+)$", record, re.M)
                sha = re.search(r"^SHA256: ([a-f0-9]{64})$", record, re.M)
                if filename and sha:
                    hashes[name + "/" + filename[1]] = sha[1]
    return hashes


def fetch_plan(plan, hashes, cache, seed):
    prefix = "file:/workbench-mirror/"
    expected = f"anthropic/pool/main/c/claude-desktop/claude-desktop_{CLAUDE_VERSION}_arm64.deb"
    wanted = set()
    for line in plan:
        uri = shlex.split(line)[0]
        if not uri.startswith(prefix):
            raise ValueError("Unexpected build package URI")
        path = unquote(uri[len(prefix):])
        if path not in hashes or not re.fullmatch(r"[a-z-]+/pool/[A-Za-z0-9_.+~:/%-]+\.deb", path) or ".." in Path(path).parts:
            raise ValueError(f"Package absent from signed apt plan: {path}")
        wanted.add(path)
    if expected not in wanted or hashes[expected] != CLAUDE_SHA:
        raise ValueError("Pinned official Claude Desktop package missing or changed")

    def package(path):
        name, relative = path.split("/", 1)
        dest = cache / path
        origin = REPOS[name][0] + "/" + relative
        if name == "anthropic":
            fetch_desktop(origin, dest, hashes[path])
        else:
            try:
                download(origin, dest, hashes[path])
            except subprocess.CalledProcessError:
                frozen = f"https://snapshot.debian.org/archive/{name}/{SNAPSHOT}/{relative}"
                download(frozen, dest, hashes[path])
        stage(dest, seed / "mirror" / path)
    print(f"Downloading {len(wanted)} resolved packages", flush=True)
    with ThreadPoolExecutor(max_workers=12) as pool:
        list(pool.map(package, wanted))
    (seed / "packages-ready").touch()


def build(app, cache, output):
    assets = app / "Contents/Resources/Linux"
    runner = app / "Contents/Helpers/vm-runner"
    if not runner.is_file() or not (assets / "seed/apks").is_dir():
        raise ValueError("Supply the released Alpine workbench with --base-app")
    cache.mkdir(parents=True, exist_ok=True)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="debian-builder-", dir=BUILD) as tmp:
        scratch = Path(tmp)
        seed = scratch / "assets/seed"
        seed.mkdir(parents=True)
        keyhome = scratch / "gnupg"
        keyhome.mkdir(mode=0o700)
        hashes = preload(cache, seed, keyhome)
        for name in ["rootfs.tgz", "modloop"]:
            stage(assets / "seed" / name, seed / name)
        for name in ["e2fsprogs", "libcom_err", "libuuid", "libblkid", "libeconf"]:
            for apk in (assets / "seed/apks").glob(name + "-*.apk"):
                stage(apk, seed / "apks" / apk.name)
        stage(assets / "vmlinuz", seed.parent / "vmlinuz")
        (seed / "desktop-version").write_text(CLAUDE_VERSION)
        shutil.copyfile(ROOT / "scripts/prepare-debian-desktop-guest.sh", seed / "session.sh")
        # Restrict ext4 to the first 6 GiB. Only this build's new private disk has a transfer tail.
        init = (ROOT / "Resources/Guest/init").read_bytes()
        old = b"-L WORKBENCH /dev/vda\n"
        if init.count(old) != 1:
            raise ValueError("Unexpected VM bootstrap disk format")
        init = init.replace(old, b"-L WORKBENCH -b 4096 /dev/vda 1572864\n")
        cpio = runpy.run_path(str(ROOT / "scripts/prepare-guest.py"))["cpio_entry"]
        with (seed.parent / "initramfs").open("wb") as ramdisk, (assets / "initramfs").open("rb") as original:
            shutil.copyfileobj(original, ramdisk)
            ramdisk.write(gzip.compress(cpio("init", init, stat.S_IFREG | 0o755, 1) + cpio("TRAILER!!!", b"", 0, 2), mtime=0))
        state = scratch / "state"
        state.mkdir()
        disk = state / "disk.img"
        with disk.open("xb") as stream:
            stream.write(b"WORKBENCH-NEW-DISK-v1\n")
            stream.truncate(8 * 1024**3)
        cmd = [runner, "--assets", seed.parent, "--state", state, "--cpus", "4", "--memory-mib", "4096", "--mode", "shell"]
        process = subprocess.Popen(cmd, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.STDOUT,
                                   text=True, errors="replace", bufsize=1)
        plan, archive = None, None
        try:
            for raw in process.stdout:
                line = raw.strip()
                if line == "BUILD-PACKAGES-BEGIN":
                    plan = []
                elif line == "BUILD-PACKAGES-END" and plan is not None:
                    fetch_plan(plan, hashes, cache, seed)
                    plan = None
                elif plan is not None:
                    if line.startswith("'file:"):
                        plan.append(line)
                elif line.startswith("BUILD-ARCHIVE "):
                    _, size, sha = line.split()
                    archive = (int(size), sha)
                    print(line, flush=True)
                elif not line.startswith("[    "):
                    print(line, flush=True)
            if process.wait() or not archive:
                raise RuntimeError("Builder VM did not finish")
        finally:
            if process.poll() is None:
                process.kill()
                process.wait()
        size, sha = archive
        if not 0 < size < 2 * 1024**3 or not re.fullmatch("[a-f0-9]{64}", sha):
            raise ValueError("Invalid image transfer")
        with tempfile.NamedTemporaryFile(dir=output.parent, delete=False) as dst:
            image = Path(dst.name)
            try:
                with disk.open("rb") as src:
                    src.seek(6 * 1024**3)
                    while size:
                        data = src.read(min(size, 1024 * 1024))
                        if not data:
                            raise IOError("Incomplete guest image")
                        dst.write(data)
                        size -= len(data)
                dst.flush()
                if digest(image) != sha:
                    raise ValueError("Compressed rootfs transport checksum mismatch")
                image.chmod(0o644)
                image.replace(output)
            finally:
                image.unlink(missing_ok=True)
        print(f"Debian rootfs: {output} ({output.stat().st_size} bytes, SHA256 {sha})")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--base-app", type=Path, default=ROOT / "dist/本地工作台.app")
    parser.add_argument("--output", type=Path, default=OUTPUT)
    parser.add_argument("--cache", type=Path, help="Keep verified apt archives for incremental developer builds")
    args = parser.parse_args()
    BUILD.mkdir(exist_ok=True)
    with (BUILD / "debian-image.lock").open("a") as lock, tempfile.TemporaryDirectory(dir=BUILD) as temporary:
        fcntl.flock(lock, fcntl.LOCK_EX)
        build(args.base_app.resolve(), args.cache.resolve() if args.cache else Path(temporary), args.output.resolve())
