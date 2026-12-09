"""Run as the unprivileged desktop user inside the disposable Debian VM."""
import json
import os
from pathlib import Path
import time


def main():
    config = json.loads(Path("/run/seed/share-test.json").read_text())
    project = Path.home() / "项目"
    assert os.geteuid() != 0
    if not config["shared"]:
        assert not (project / "from-guest.txt").exists()
        assert (project / "readme.txt").read_text() == config["legacy"]
        print("QA-PROJECT=revoked", flush=True)
        return

    assert (project / "readme.txt").read_text() == "host-only change"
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
