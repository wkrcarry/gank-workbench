#!/usr/bin/env python3
"""Export only immutable build inputs from a known-good desktop app for private CI."""
import argparse
import hashlib
import io
from pathlib import Path
import tarfile
import zlib


def entry(archive, name, size, source):
    # Fixed metadata makes an export of identical input files reproducible.
    info = tarfile.TarInfo(name)
    info.size = size
    info.mode = 0o644
    archive.addfile(info, source)


def export(app, output):
    root = Path(__file__).resolve().parents[1]
    assets = app / "Contents/Resources/DesktopLinux"
    seed = assets / "seed"
    paths = {
        "desktop-boot/vmlinuz": assets / "vmlinuz",
        "desktop-boot/seed/modloop": seed / "modloop",
        "desktop-boot/seed/rootfs.tgz": seed / "rootfs.tgz",
        "debian/debian-rootfs.tgz": seed / "debian-rootfs.tgz",
        "clipboard/spice-vdagent.deb": seed / "spice-vdagent.deb",
    }
    for package in ["e2fsprogs", "e2fsprogs-libs", "libblkid", "libcom_err", "libeconf", "libuuid"]:
        (apk,) = (seed / "apks").glob(package + "-[0-9]*.apk")
        paths["desktop-boot/seed/apks/" + apk.name] = apk
    for line in (root / "scripts/desktop-drop-wheels.lock").read_text().splitlines():
        name = line.split()[1].rsplit("/", 1)[1]
        paths["drop-wheels/" + name] = seed / name

    # The first gzip member is Alpine's original ramdisk. Project-specific
    # init overlays must always come from the source revision being built.
    ramdisk = (assets / "initramfs").read_bytes()
    decoder = zlib.decompressobj(16 + zlib.MAX_WBITS)
    decoder.decompress(ramdisk)
    if not decoder.eof:
        raise ValueError("Incomplete base initramfs")
    base = ramdisk[:len(ramdisk) - len(decoder.unused_data)]
    if hashlib.sha256(base).hexdigest() != "65ae5fdda5e87a355b0f7636aca3d0ca386e43947a64c8dd37230ac28e16f819":
        raise ValueError("Base initramfs does not match the pinned Alpine release")

    with tarfile.open(output, "x:") as archive:
        entry(archive, "desktop-boot/initramfs", len(base), io.BytesIO(base))
        for name, path in sorted(paths.items()):
            with path.open("rb") as source:
                entry(archive, name, path.stat().st_size, source)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("app", type=Path)
    parser.add_argument("archive", type=Path)
    args = parser.parse_args()
    export(args.app, args.archive)
