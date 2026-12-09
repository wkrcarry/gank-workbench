"""Prepare the x64 Debian template in a disposable, network-enabled build VM."""
import argparse
import hashlib
from pathlib import Path
import os
import subprocess
import tempfile
from urllib.parse import urlsplit

from media import iso, qemu_acceleration

HERE = Path(__file__).resolve().parent
CACHE = HERE.parent / ".guest-build/windows"
ARTIFACTS = {
    "debian.qcow2": ("https://cloud.debian.org/images/cloud/trixie/20261208-2686/debian-13-generic-amd64-20261208-2686.qcow2", "sha512",
                     "2f6149e776a8d64b7d3d4625786ac51e0ce39804d1f8bfe4b6a38ad08b67d670d5812a2b1707294878312afad6dcce587b47d40b90954a467ad919204e9b2d78"),
    "claude.bin": ("https://downloads.claude.ai/claude-code-releases/2.1.332/linux-x64/claude", "sha256",
                   "a2df1f41bb00250992926420d0063f89b127cb81abdd284dbefb80c50ff1d026"),
    "desktop.deb": ("https://downloads.claude.ai/claude-desktop/apt/stable/pool/main/c/claude-desktop/claude-desktop_18.35363.2_amd64.deb",
                    "sha256", "524f1235f3d5b49bcd7351569def75c5744155d81db4f1c2d05c42e94f40ea40"),
}


def download(path, url, algo, expected):
    def valid(file):
        if not file.is_file():
            return False
        with file.open("rb") as stream:
            return hashlib.file_digest(stream, algo).hexdigest() == expected
    if valid(path):
        return
    temp = path.with_suffix(".download")
    subprocess.run(["curl.exe", "-q", "-fLsS", "--retry", "3", "--max-time", "900", "-o", temp, url], check=True)
    if not valid(temp):
        raise ValueError(f"{path.name} checksum mismatch")
    os.replace(temp, path)


def build(qemu, output, proxy):
    CACHE.mkdir(parents=True, exist_ok=True)
    output.parent.mkdir(parents=True, exist_ok=True)
    if proxy:
        url = urlsplit(proxy)
        if url.scheme != "http" or url.hostname not in ("127.0.0.1", "localhost") or not url.port or url.username or url.password:
            raise ValueError("Build proxy must be a local HTTP proxy without credentials")
        proxy = f"http://10.0.2.2:{url.port}"
    for file, args in ARTIFACTS.items():
        download(CACHE / file, *args)
    with tempfile.TemporaryDirectory(dir=output.parent, prefix="image-build-") as scratch:
        stage = Path(scratch)
        disk = stage / "base.qcow2"
        img = qemu / "qemu-img.exe"
        subprocess.run([img, "convert", "-O", "qcow2", CACHE / "debian.qcow2", disk], check=True)
        subprocess.run([img, "resize", disk, "8G"], check=True)
        iso(stage / "seed.iso", {"user-data": (HERE / "provision.sh").read_bytes().replace(b"\r\n", b"\n"),
            "meta-data": b"instance-id: gank-image-build\nlocal-hostname: workbench-build\n",
            "build-proxy": proxy.encode(), "desktop.deb": CACHE / "desktop.deb", "claude.bin": CACHE / "claude.bin"}, "CIDATA")
        log = CACHE / "image-build.log"
        with log.open("wb") as serial:
            subprocess.run([qemu / "qemu-system-x86_64.exe", "-L", qemu / "share",
                "-machine", "q35", *qemu_acceleration(), "-smp", "4", "-m", "4096",
                "-drive", "file=base.qcow2,if=virtio,format=qcow2,discard=unmap", "-cdrom", "seed.iso",
                "-nic", "user,model=virtio-net-pci", "-display", "none", "-serial", "stdio", "-monitor", "none", "-no-reboot"],
                cwd=stage, stdout=serial, timeout=7200, check=True)
        if not any(line.endswith(b"WORKBENCH_BUILD_OK") for line in log.read_bytes().splitlines()):
            raise RuntimeError(f"Debian template preparation failed. See {log}")
        subprocess.run([img, "check", disk], check=True)
        os.replace(disk, output)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", required=True, type=Path)
    parser.add_argument("--output", required=True, type=Path)
    parser.add_argument("--build-proxy", default="")
    args = parser.parse_args()
    build(args.qemu.resolve(), args.output.resolve(), args.build_proxy)
