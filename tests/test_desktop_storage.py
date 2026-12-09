"""Check both ext4 pressure signals without a VM."""
from pathlib import Path
import runpy
import struct
from types import SimpleNamespace
import unittest
from unittest.mock import patch


storage = runpy.run_path(str(Path(__file__).resolve().parents[1] / "Resources/Debian/desktop-storage.py"))


class DesktopStorageTests(unittest.TestCase):
    def test_grow_to_complete_flex_groups(self):
        sb = bytearray(1024)
        struct.pack_into("<I", sb, 32, 32768)
        struct.pack_into("<I", sb, 96, 0x200)
        sb[372] = 4
        two_gib_blocks = (2 << 30) // 4096
        initial_blocks = 5_000_000_000 // 4096
        first = storage["aligned_target"](sb, initial_blocks + two_gib_blocks)
        self.assertEqual(first * 4096, 6 << 30)
        self.assertEqual(storage["aligned_target"](sb, first + two_gib_blocks) * 4096, 8 << 30)
        self.assertEqual(storage["aligned_target"](sb, first + 1024), first)

    def test_pressure_thresholds(self):
        for free_kib, inodes, expected in [
            (2 << 20, 200_000, False),
            (1 << 20, 200_000, True),
            (2 << 20, 20_000, True),
        ]:
            with self.subTest(free_kib=free_kib, inodes=inodes):
                fs = SimpleNamespace(f_bavail=free_kib, f_frsize=1024, f_favail=inodes)
                self.assertEqual(storage["needs_growth"](fs), expected)

    def test_low_host_space_does_not_touch_disk(self):
        # 1 GiB is still writable inside ext4. With 3 GiB free on the Mac,
        # the rest is the host reserve and must not fund another increment.
        root = SimpleNamespace(f_bavail=1 << 20, f_frsize=1024, f_favail=200_000)
        host = SimpleNamespace(f_bavail=3 << 20, f_frsize=1024)
        with patch("os.statvfs", side_effect=[root, host]), patch("builtins.open") as disk:
            self.assertIn("本机可用空间不足", storage["grow_if_needed"]())
            disk.assert_not_called()


if __name__ == "__main__":
    unittest.main()
