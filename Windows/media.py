"""Create read-only NoCloud and session media without mounting Windows volumes."""
import io
import os
from pathlib import Path
import pycdlib


def qemu_acceleration():
    # Nested hosts can expose WHPX but fail to deliver guest interrupts.
    if os.environ.get("WORKBENCH_QEMU_ACCEL") == "tcg":
        return ["-accel", "tcg"]
    return ["-accel", "whpx", "-accel", "tcg"]


def iso(output, files, label):
    image = pycdlib.PyCdlib()
    image.new(vol_ident=label, rock_ridge="1.09", joliet=3)
    streams = []
    try:
        for i, (name, value) in enumerate(files.items()):
            paths = dict(iso_path=f"/F{i:04d}.DAT;1", rr_name=name, joliet_path="/" + name)
            if isinstance(value, Path):
                image.add_file(str(value), **paths)
            else:
                stream = io.BytesIO(value)
                streams.append(stream)
                image.add_fp(stream, len(value), **paths)
        image.write(str(output))
    finally:
        image.close()
        for stream in streams:
            stream.close()
