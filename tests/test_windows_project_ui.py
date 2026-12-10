"""Exercise the Windows workbench project controls with real Tk widgets."""
from pathlib import Path
import os
import sys
import tempfile
import unittest
from unittest.mock import patch

sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "Windows"))
try:
    import tkinter as tk
    import store
    import workbench
except ImportError:
    if os.name != "nt":
        raise unittest.SkipTest("Windows host UI dependencies unavailable")
    raise


class ProjectControlsTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.folder = Path(temp.name) / "项目"
        self.folder.mkdir()
        data = self.folder.parent / "data"
        for change in (patch.object(store, "DATA", data), patch.object(workbench, "DATA", data),
                       patch.object(Path, "home", return_value=data / "home")):
            change.start()
            self.addCleanup(change.stop)
        self.root = tk.Tk()
        self.root.withdraw()
        self.addCleanup(self.root.destroy)
        self.app = workbench.Workbench(self.root)
        change = patch.object(workbench.messagebox, "showerror")
        self.error = change.start()
        self.addCleanup(change.stop)

    def choose(self, folder):
        with patch.object(workbench.filedialog, "askdirectory", return_value=str(folder)):
            self.app.choose_button.invoke()
        self.error.assert_not_called()

    def test_authorize_replace_and_revoke(self):
        self.assertFalse(self.app.access_button.winfo_manager())
        self.choose(self.folder)
        self.assertEqual(store.load()[0]["project"]["access"], "ro")
        self.assertIn("/mnt/host-project/项目", self.app.project_text.get())
        for answer, mode in ((False, "ro"), (True, "rw")):
            with patch.object(workbench.messagebox, "askyesno", return_value=answer):
                self.app.access_button.invoke()
            self.assertEqual(store.load()[0]["project"]["access"], mode)
        self.app.access_button.invoke()
        self.assertEqual(store.load()[0]["project"]["access"], "ro")
        with patch.object(workbench.messagebox, "askyesno", return_value=True):
            self.app.access_button.invoke()
        other = self.folder.parent / "另一个项目"
        other.mkdir()
        self.choose(other)
        self.assertEqual(store.load()[0]["project"], store.grant(other, "ro"))
        self.app.revoke_button.invoke()
        self.assertIsNone(store.load()[0]["project"])
        self.assertFalse(self.app.revoke_button.winfo_manager())
        self.error.assert_not_called()

    def test_replaced_folder_cannot_gain_write_access(self):
        self.choose(self.folder)
        previous = store.load()[0]["project"]
        self.folder.rename(self.folder.with_name("原目录"))
        self.folder.mkdir()
        with patch.object(workbench.messagebox, "askyesno", return_value=True):
            self.app.access_button.invoke()
        self.error.assert_called_once()
        self.assertEqual(store.load()[0]["project"], previous)

    def test_cli_menu_transfers_use_cli_disk(self):
        menu = self.app.menubar
        cli = menu.nametowidget(menu.entrycget("命令行", "menu"))
        for label, mode in (("导入项目副本…", "import"), ("导出项目副本…", "export")):
            with patch.object(workbench.filedialog, "askdirectory", return_value=str(self.folder)), \
                    patch.object(workbench, "Session") as session, patch.object(self.app, "background"):
                cli.invoke(label)
            session.assert_called_once()
            self.assertEqual(session.call_args.args[1], mode)
            self.assertEqual(session.call_args.args[4], str(self.folder))
            self.assertFalse(session.call_args.kwargs.get("desktop_disk", False))
            self.assertEqual(menu.entrycget("命令行", "state"), "disabled")
            self.app.active = None
            self.app.busy(False)
        self.error.assert_not_called()


if __name__ == "__main__":
    unittest.main()
