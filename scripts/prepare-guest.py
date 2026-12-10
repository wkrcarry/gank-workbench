#!/usr/bin/env python3
"""Build verified ARM64 Alpine boot assets for the local Apple VZ app."""
import argparse
import concurrent.futures
import fcntl
import gzip
import hashlib
import os
from pathlib import Path
import shutil
import stat
import struct
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parent.parent
SOURCES = ROOT / "Resources/Guest"
BUILD = ROOT / ".guest-build"
ASSETS = BUILD / "assets"
SEED = ASSETS / "seed"
ALPINE = "https://dl-cdn.alpinelinux.org/alpine/v3.25"
RELEASE = f"{ALPINE}/releases/aarch64"
FILES = [
    ("vmlinuz", f"{RELEASE}/netboot/vmlinuz-virt", "fac19d8a244a8bf921081ff993c299220f9eafe2410343cc9c217a745eeeaa43"),
    ("initramfs", f"{RELEASE}/netboot/initramfs-virt", "65ae5fdda5e87a355b0f7636aca3d0ca386e43947a64c8dd37230ac28e16f819"),
    ("modloop", f"{RELEASE}/netboot/modloop-virt", "460f9c58f4b86396704ba2149aa4cd3a5048048376ff79aa95bf35cab560c99f"),
    ("rootfs.tgz", f"{RELEASE}/alpine-minirootfs-3.25.0-aarch64.tar.gz", "d5b86450b26f7c28fd3a9384615e5b7054d1fb16addcabd8444478598dfb7672"),
    ("claude.zst", "https://downloads.claude.ai/claude-code-releases/2.1.332/linux-arm64-musl/claude.zst", "03aecafd85b1f8668bb50bbb18ca5745e68b83c7ba38064dd2acce5d6e0afa5f"),
]


def sha256(path):
    with path.open("rb") as f:
        digest = hashlib.sha256()
        for chunk in iter(lambda: f.read(1024 * 1024), b""):
            digest.update(chunk)
        return digest.hexdigest()


def fetch(job):
    dest, url, digest = job
    if dest.is_file() and sha256(dest) == digest:
        return
    with tempfile.TemporaryDirectory(dir=dest.parent) as scratch:
        download = Path(scratch) / dest.name
        subprocess.run(["/usr/bin/curl", "-fLsS", "--retry", "3", "--connect-timeout", "15",
                        "--max-time", "360", url, "-o", download], check=True)
        if sha256(download) != digest:
            raise ValueError(f"Checksum mismatch for {dest.name} from {url}")
        download.replace(dest)


def cpio_entry(name, data, mode, ino):
    name = name.encode() + b"\0"
    fields = (ino, mode, 0, 0, 1, 0, len(data), 0, 0, 0, 0, len(name), 0)
    header = b"070701" + b"".join(f"{v:08x}".encode() for v in fields) + name
    return header + b"\0" * (-len(header) % 4) + data + b"\0" * (-len(data) % 4)


def prepare():
    cache = BUILD / "cache"
    cache.mkdir(exist_ok=True)
    apk_dir = SEED / "apks"
    apk_dir.mkdir(parents=True, exist_ok=True)
    jobs = [(cache / name, url, digest) for name, url, digest in FILES]
    for lock, directory in [("packages.lock", apk_dir), ("browser-packages.lock", SEED / "browser-apks")]:
        directory.mkdir(parents=True, exist_ok=True)
        keep = set()
        for line in (SOURCES / lock).read_text().splitlines():
            digest, package = line.split()
            repo, name = package.split("/")
            keep.add(name)
            jobs.append((directory / name, f"{ALPINE}/{repo}/aarch64/{name}", digest))
        foreign = {p.name for p in directory.glob("*.apk")} - keep
        if foreign:
            raise RuntimeError(f"Unexpected APKs in generated seed, remove before packaging: {foreign}")
    with concurrent.futures.ThreadPoolExecutor(max_workers=6) as pool:
        list(pool.map(fetch, jobs))
    # VZLinuxBootLoader reads an arm64 Image; Alpine distributes an EFI zboot wrapper.
    wrapped = (cache / "vmlinuz").read_bytes()
    if wrapped[4:8] != b"zimg" or wrapped[24:28] != b"gzip":
        raise ValueError("Unrecognized Alpine EFI zboot image")
    offset, count = struct.unpack_from("<II", wrapped, 8)
    kernel = gzip.decompress(wrapped[offset:offset + count])
    if kernel[56:60] != b"ARM\x64":
        raise ValueError("Invalid decompressed ARM64 Image")
    tmp_kernel = ASSETS / "vmlinuz.tmp"
    tmp_kernel.write_bytes(kernel)
    tmp_kernel.replace(ASSETS / "vmlinuz")
    for name in ("rootfs.tgz", "modloop", "claude.zst"):
        src = cache / name
        dest = SEED / name
        if dest.exists() and os.path.samefile(src, dest):
            continue
        tmp = dest.with_suffix(".link.tmp")
        tmp.unlink(missing_ok=True)
        os.link(src, tmp)
        tmp.replace(dest)
    # The Linux initramfs format supports concatenated gzip cpio archives.
    overlay = cpio_entry("init", (SOURCES / "init").read_bytes(), stat.S_IFREG | 0o755, 1)
    overlay += cpio_entry("TRAILER!!!", b"", 0, 2)
    tmp = ASSETS / "initramfs.tmp"
    with tmp.open("wb") as out, (cache / "initramfs").open("rb") as base:
        shutil.copyfileobj(base, out)
        out.write(gzip.compress(overlay, mtime=0))
    tmp.replace(ASSETS / "initramfs")
    for script in (SOURCES / "session.sh", SOURCES / "terminal.sh", ROOT / "Networking/workbench-proxy",
                   SOURCES / "guest_browser.py", SOURCES / "guest-open.py", SOURCES / "project_transfer.py"):
        dest = SEED / script.name
        shutil.copyfile(script, dest)
        dest.chmod(0o755)
    print(f"Prepared verified guest assets: {ASSETS}")


def copy_debian_package(seed, cached, pool_path, digest, snapshot_id):
    """Keep a verified Debian package, including its license, in the read-only seed."""
    cached.parent.mkdir(parents=True, exist_ok=True)
    try:
        fetch((cached, f"https://deb.debian.org/debian/pool/main/{pool_path}", digest))
    except subprocess.CalledProcessError:
        fetch((cached, f"https://snapshot.debian.org/file/{snapshot_id}", digest))
    shutil.copyfile(cached, seed / cached.name)


def package_desktop(linux, rootfs, output):
    """Reuse the verified boot kernel and add the Debian first-boot entry point."""
    source = ROOT / "Resources/Debian"
    seed = output / "seed"
    apks = seed / "apks"
    apks.mkdir(parents=True)
    copy_debian_package(seed, BUILD / "clipboard/spice-vdagent.deb",
                        "s/spice-vdagent/spice-vdagent_0.22.1-4.1+deb13u1_arm64.deb",
                        "262de60f4aca3ee00d748f85e6f46d3f1dbf97b27c70843998a58fb27004a745",
                        "bc8718446cc73ba71128b33d885e798c6a25a0b4")
    copy_debian_package(seed, BUILD / "panel/tint2.deb", "t/tint2/tint2_17.0.1-1.2_arm64.deb",
                        "6f957aab718094cdffeba7fd270f9bd0161bc12fda9be898f9680b93bb7c2e90",
                        "0776310a1233d611d9eb0e3f2175b80aae37c885")
    subprocess.run(["cp", "-c", linux / "vmlinuz", output], check=True)
    with (linux / "initramfs").open("rb") as base, (output / "initramfs").open("wb") as image:
        shutil.copyfileobj(base, image)
        init = cpio_entry("init", (source / "init").read_bytes(), stat.S_IFREG | 0o755, 1)
        image.write(gzip.compress(init + cpio_entry("TRAILER!!!", b"", 0, 2), mtime=0))
    for name in ["modloop", "rootfs.tgz"]:
        subprocess.run(["cp", "-c", linux / "seed" / name, seed], check=True)
    for script in (ROOT / "Networking/workbench-proxy", SOURCES / "project_transfer.py"):
        shutil.copyfile(script, seed / script.name)
        (seed / script.name).chmod(0o755)
    # Bootstrap mke2fs uses only these six small packages from the terminal image.
    for package in ["e2fsprogs", "e2fsprogs-libs", "libblkid", "libcom_err", "libeconf", "libuuid"]:
        (apk,) = (linux / "seed/apks").glob(f"{package}-[0-9]*.apk")
        shutil.copy2(apk, apks)
    for script in source.iterdir():
        if script.is_file() and script.name != "init":
            dest = seed / script.name
            shutil.copyfile(script, dest)
            dest.chmod(0o755 if script.stat().st_mode & stat.S_IXUSR else 0o644)
    subprocess.run(["cp", "-c", rootfs, seed / "debian-rootfs.tgz"], check=True)
    # Pure Python X11 drag-and-drop dependencies, used from the read-only seed on existing disks too.
    cache = BUILD / "drop-wheels"
    cache.mkdir(parents=True, exist_ok=True)
    for line in (ROOT / "scripts/desktop-drop-wheels.lock").read_text().splitlines():
        digest, url = line.split()
        wheel = cache / url.rsplit("/", 1)[1]
        fetch((wheel, url, digest))
        shutil.copyfile(wheel, seed / wheel.name)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--desktop", nargs=3, type=Path, metavar=("LINUX", "ROOTFS", "OUTPUT"))
    options = parser.parse_args()
    if options.desktop:
        package_desktop(*options.desktop)
    else:
        BUILD.mkdir(exist_ok=True)
        with (BUILD / "prepare.lock").open("a") as lock:
            fcntl.flock(lock, fcntl.LOCK_EX)
            prepare()
