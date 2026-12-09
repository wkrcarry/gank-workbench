"""Run as the unprivileged desktop user inside the disposable Debian VM."""
import json
import os
from pathlib import Path
import time


def main():
    config = json.loads(Path("/run/seed/share-test.json").read_text())
    assert os.geteuid() != 0
    home = Path.home()
    mounts = Path("/mnt/host-project")
    first = home / config["first_name"]
    collision = home / config["collision_name"]
    marker = collision / "local-only.txt"
    name = config["name"]
    if name == config["first_name"]:
        collision.mkdir()
        marker.write_text(config["legacy"])
    else:
        assert not os.path.lexists(first), "previous project shortcut is still present"
        assert not os.path.lexists(mounts / first.name), "previous project is still mounted"
        assert marker.read_text() == config["legacy"], "guest's same-name folder was overwritten"
        assert not (collision / "readme.txt").exists(), "local folder was replaced by a share"
    if name is None:
        assert not os.path.lexists(mounts / collision.name), "revoked share is still visible"
        local = home / "项目"
        assert not (local / "from-guest.txt").exists()
        assert (local / "readme.txt").read_text() == config["legacy"]
        print("QA-PROJECT=revoked", flush=True)
        return

    assert not os.path.lexists(home / "项目"), "legacy alias still points at a shared session"
    project = first if name == first.name else mounts / name
    assert project.resolve(strict=True) == mounts / name, "canonical path lost the original name"
    assert (project / "readme.txt").read_text() == "host-only change: " + name
    for link in ("outside-absolute", "outside-relative"):
        assert (project / link).is_symlink(), link
        try:
            (project / link).read_bytes()
        except (FileNotFoundError, PermissionError):
            pass
        else:
            raise AssertionError(f"host sibling readable through {link}")
    (project / "readme.txt").write_text("guest changed existing file")
    temp = project / "from-guest.tmp"
    temp.write_text(config["legacy"])
    temp.replace(project / "from-guest.txt")
    (project / "delete-me.txt").unlink()
    for _ in range(120):
        if (project / "from-host.txt").is_file():
            assert (project / "from-host.txt").read_text() == config["legacy"]
            print("QA-PROJECT=shared", flush=True)
            return
        time.sleep(.25)
    raise AssertionError("host edit did not become visible in the guest")


if __name__ == "__main__":
    main()
