"""Package the Windows application and its VM runtime in dist/GankWorkbench."""
import argparse
import filecmp
from pathlib import Path
import shutil
import subprocess
import sys
from importlib.util import find_spec

from build_image import build, download

HERE = Path(__file__).resolve().parent
ROOT = HERE.parent
DIST = ROOT / "dist/GankWorkbench"
STAGE = ROOT / ".guest-build/windows/packaging"


def install_file(source, dest):
    if not dest.is_file() or not filecmp.cmp(source, dest, shallow=False):
        shutil.copy2(source, dest)


def compile_go(go, project, target):
    subprocess.run([go, "test", "./..."], cwd=project, check=True)
    subprocess.run([go, "build", "-trimpath", "-ldflags=-s -w", "-o", target, "."], cwd=project, check=True)


def package(qemu, go):
    rt = DIST / "runtime"
    rt.mkdir(parents=True, exist_ok=True)
    assets = rt / "desktop-assets"
    assets.mkdir(exist_ok=True)
    for line in (ROOT / "scripts/desktop-drop-wheels.lock").read_text().splitlines():
        digest, url = line.split()
        download(assets / url.rsplit("/", 1)[1], url, "sha256", digest)
    download(assets / "xclip.deb", "https://deb.debian.org/debian/pool/main/x/xclip/xclip_0.13-4_amd64.deb",
             "sha256", "14203d9a0138996c647d603fcadd79e6765a0a124f606e386215325ac13ece76")
    # Keep the complete package, including /usr/share/doc/tint2/copyright.
    download(assets / "tint2.deb", "https://deb.debian.org/debian/pool/main/t/tint2/tint2_17.0.1-1.2_amd64.deb",
             "sha256", "cf87a1119787d7bfae48007806c9c42f73e7309c8c1a2f931478d8d2bfc4c51e")
    compile_go(go, ROOT / "ExitPolicyGo", rt / "exit-policy.exe")
    compile_go(go, HERE / "share", rt / "project-share.exe")
    target = rt / "qemu"
    target.mkdir(exist_ok=True)
    for file in [*qemu.glob("*.dll"), *qemu.glob("COPYING*"), qemu / "qemu-system-x86_64.exe", qemu / "qemu-img.exe"]:
        install_file(file, target / file.name)
    (target / "share").mkdir(exist_ok=True)
    for name in ("bios-256k.bin", "bios.bin", "vgabios-virtio.bin", "kvmvapic.bin", "linuxboot_dma.bin", "efi-virtio.rom"):
        install_file(qemu / "share" / name, target / "share" / name)
    legal = rt / "licenses"
    legal.mkdir(exist_ok=True)
    shutil.copyfile(ROOT / "ExitPolicyGo/LICENSE", legal / "Super-Cage.txt")
    source = ROOT / "ExitPolicyGo/internal/exitpolicy/data"
    for name in ("LICENSE", "source.json"):
        shutil.copyfile(source / name, legal / name)
    STAGE.mkdir(parents=True, exist_ok=True)
    args = [sys.executable, "-m", "PyInstaller", "--noconfirm", "--onedir", "--windowed", "--name", "GankWorkbench",
            "--specpath", STAGE, "--distpath", STAGE / "dist", "--workpath", STAGE / "work", "--paths", ROOT / "Resources/Guest"]
    tkdnd = Path(find_spec("tkinterdnd2").origin).parent / "tkdnd"
    for folder in ("win-x64", "win-x64-tcl9"):
        args += ["--add-data", f"{tkdnd / folder};tkinterdnd2/tkdnd/{folder}"]
    for name in ("launch.sh", "session.sh", "browser.sh", "guest.py", "guest-clipboard.py"):
        args += ["--add-data", f"{HERE / name};."]
    for name in ("Guest/terminal.sh", "Guest/project_transfer.py", "Debian/check-desktop-exit.py", "Debian/workbench-browser.desktop",
                 "Debian/desktop-drop.py", "Debian/open-claude", "Debian/tint2rc"):
        args += ["--add-data", f"{ROOT / 'Resources' / name};guest-assets"]
    subprocess.run(args + [HERE / "workbench.py"], check=True)
    shutil.copytree(STAGE / "dist/GankWorkbench", DIST, dirs_exist_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--qemu", type=Path, required=True)
    parser.add_argument("--go", default="go")
    parser.add_argument("--build-proxy", default="")
    parser.add_argument("--package-only", action="store_true", help="Reuse a separately built base.qcow2")
    args = parser.parse_args()
    qemu = args.qemu.resolve()
    package(qemu, args.go)
    if not args.package_only:
        build(qemu, DIST / "runtime/base.qcow2", args.build_proxy)
    print(DIST / "GankWorkbench.exe")
