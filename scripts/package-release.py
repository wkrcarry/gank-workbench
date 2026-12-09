"""Archive the tested application bundles and checksum the files for publication."""
import hashlib
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import zipfile


DIST = Path(__file__).resolve().parents[1] / "dist"
OUT = DIST / "release"


def archive(name, bundle, required):
    for relative in required:
        path = bundle / relative
        if not path.is_file() or not path.stat().st_size:
            raise ValueError(f"Missing release component: {path}")
    OUT.mkdir(exist_ok=True)
    with tempfile.TemporaryDirectory(dir=OUT) as stage:
        path = Path(stage) / f"GankWorkbench-{name}.zip"
        if sys.platform == "darwin":
            subprocess.run(["codesign", "--verify", "--deep", "--strict", bundle], check=True)
            subprocess.run(["ditto", "-c", "-k", "--sequesterRsrc", "--keepParent", bundle, path], check=True)
        else:
            with zipfile.ZipFile(path, "w", compression=zipfile.ZIP_DEFLATED) as output:
                for file in sorted(bundle.rglob("*")):
                    if file.is_file():
                        output.write(file, file.relative_to(bundle.parent))
        if path.stat().st_size >= 2**31:
            raise ValueError(f"{path.name} exceeds the GitHub Release asset size limit")
        with zipfile.ZipFile(path) as output:
            for relative in required:
                output.getinfo(f"{bundle.name}/{relative}")
            bad = output.testzip()
            if bad:
                raise ValueError(f"Corrupt archive member: {bad}")
        with path.open("rb") as stream:
            digest = hashlib.file_digest(stream, "sha256").hexdigest()
        checksum = path.with_suffix(".zip.sha256")
        checksum.write_text(f"{digest}  {path.name}\n", encoding="ascii", newline="\n")
        os.replace(path, OUT / path.name)
        os.replace(checksum, OUT / checksum.name)
        print(f"{digest}  {path.name}", flush=True)


if __name__ == "__main__":
    if sys.platform == "win32":
        archive("windows-x64", DIST / "GankWorkbench", (
            "GankWorkbench.exe", "_internal/launch.sh", "runtime/base.qcow2",
            "runtime/exit-policy.exe", "runtime/project-share.exe", "runtime/qemu/qemu-system-x86_64.exe"))
    elif sys.platform == "darwin":
        for variant, app, assets in (("cli", "本地工作台", "Linux"), ("desktop", "Gank 工作台", "DesktopLinux")):
            archive(f"macos-arm64-{variant}", DIST / f"{app}.app", (
                "Contents/MacOS/ClaudeSandbox", "Contents/Helpers/exit-policy", "Contents/Helpers/vm-runner",
                f"Contents/Resources/{assets}/initramfs", f"Contents/Resources/{assets}/seed/rootfs.tgz",
                f"Contents/Resources/{assets}/seed/" + ("debian-rootfs.tgz" if variant == "desktop" else "claude.zst")))
    else:
        sys.exit("Run on the native Mac or Windows build host.")
