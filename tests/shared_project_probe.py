"""Run as the unprivileged desktop user inside the disposable Debian VM."""
import errno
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
    work_copy = Path("/run/工作副本")
    assert work_copy.samefile("/var/lib/workbench-project/active")
    assert work_copy.resolve().parent == home / "workspace-imports"
    copied_readme = work_copy / "readme.txt"
    reviewed_text = config["legacy"] + " · 从副本编辑"
    if name == config["first_name"]:
        assert copied_readme.read_text() == config["legacy"]
        copied_readme.write_text(reviewed_text)
        collision.mkdir()
        marker.write_text(config["legacy"])
    else:
        assert copied_readme.read_text() == reviewed_text, "work copy edit did not survive restart"
        assert not os.path.lexists(first), "previous project shortcut is still present"
        assert not os.path.lexists(mounts / first.name), "previous project is still mounted"
        assert marker.read_text() == config["legacy"], "guest's same-name folder was overwritten"
        assert not (collision / "readme.txt").exists(), "local folder was replaced by a share"
    if name is None:
        assert not os.path.lexists(mounts / collision.name), "revoked share is still visible"
        local = home / "项目"
        assert not (local / "from-guest.txt").exists()
        assert local.samefile(work_copy)
        (work_copy / "副本新增.txt").write_text(config["legacy"])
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
    if config["read_only"]:
        assert os.statvfs(project).f_flag & os.ST_RDONLY
        for path in ("readme.txt", "linked-file.txt", "created.txt"):
            try:
                (project / path).write_text("write attempted")
            except OSError as exc:
                assert exc.errno in (errno.EROFS, errno.EACCES, errno.EPERM), exc
            else:
                raise AssertionError(f"read-only share accepted a write to {path}")
        try:
            (project / "delete-me.txt").unlink()
        except OSError as exc:
            assert exc.errno in (errno.EROFS, errno.EACCES, errno.EPERM), exc
        else:
            raise AssertionError("read-only share accepted a deletion")
    else:
        assert not (os.statvfs(project).f_flag & os.ST_RDONLY)
        (project / "readme.txt").write_text("guest changed existing file")
        temp = project / "from-guest.tmp"
        temp.write_text(config["legacy"])
        temp.replace(project / "from-guest.txt")
        (project / "delete-me.txt").unlink()
    for _ in range(120):
        if (project / "from-host.txt").is_file():
            assert (project / "from-host.txt").read_text() == "host live addition: " + name
            print("QA-PROJECT=shared", flush=True)
            return
        time.sleep(.25)
    raise AssertionError("host edit did not become visible in the guest")


if __name__ == "__main__":
    main()
