"""Exercise the native SDL/Tk window and real clipboard in a private Windows window station."""
import ctypes
from ctypes import wintypes
import io
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import threading
import time
from types import SimpleNamespace
from unittest.mock import patch
from uuid import uuid4

if os.name != "nt":
    import unittest
    raise unittest.SkipTest("Windows desktop integration")

import win32con
import win32event
import win32process
import win32service

ROOT = Path(__file__).resolve().parents[1]


def exercise(station):
    # Each window station owns a separate clipboard. Check before writing anything.
    api = ctypes.WinDLL("user32")
    api.GetProcessWindowStation.restype = wintypes.HANDLE
    name = ctypes.create_unicode_buffer(256)
    used = wintypes.DWORD()
    assert api.GetUserObjectInformationW(wintypes.HANDLE(api.GetProcessWindowStation()), 2, name,
                                         ctypes.sizeof(name), ctypes.byref(used)) and (name.value == station or station == "display")
    sys.path.insert(0, str(ROOT / "Windows"))
    import win32gui
    from PIL import Image
    from tkinterdnd2 import TkinterDnD
    from clipboard_sync import WindowsClipboard
    from desktop_window import DesktopWindow
    from desktop_drop import DesktopDrop
    from store import RUNTIME

    manager = TkinterDnD.Tk()
    manager.update()
    if station != "display":
        host = WindowsClipboard(manager.winfo_id())
        assert host.write("text", "私有测试".encode(), lambda: True)
        assert host.read() == ("text", "私有测试".encode())
        assert not host.write("text", b"paused", lambda: False)
        data = io.BytesIO()
        Image.new("RGBA", (4, 3), (10, 20, 30, 100)).save(data, "PNG")
        assert host.write("png", data.getvalue(), lambda: True)
        assert host.read() == ("png", data.getvalue())
        manager.destroy()
        return
    qemu = RUNTIME / "qemu"
    with subprocess.Popen([qemu / "qemu-system-x86_64.exe", "-L", qemu / "share", "-machine", "q35",
                           "-accel", "tcg", "-nic", "none", "-vga", "virtio", "-S", "-m", "64", "-display", "sdl,gl=off"],
                          env={**os.environ, "SDL_RENDER_DRIVER": "software"},
                          stderr=subprocess.PIPE, creationflags=subprocess.CREATE_NO_WINDOW) as process:
        session = SimpleNamespace(process=process, spec={"shareClipboard": False}, desktop_size=(640, 480),
                                  stop_requested=threading.Event(), stop=lambda: None, report=lambda _: None)
        try:
            window = DesktopWindow(manager, session)
            deadline = time.monotonic() + 20
            while not window.sdl and time.monotonic() < deadline and process.poll() is None:
                manager.update()
                time.sleep(.04)
            if process.poll() is not None:
                raise RuntimeError(process.stderr.read().decode(errors="replace"))
            assert window.sdl and win32gui.GetParent(window.sdl) == window.screen.winfo_id()
            assert not win32gui.GetWindowLong(window.sdl, win32con.GWL_EXSTYLE) & win32con.WS_EX_ACCEPTFILES
            assert window.screen.dnd_bind("<<Drop:DND_Files>>")
            window.window.geometry("800x610")
            deadline = time.monotonic() + 4
            while time.monotonic() < deadline:
                manager.update()
                if window.screen.winfo_width() >= 790:
                    break
                time.sleep(.04)
            assert win32gui.GetClientRect(window.sdl) == win32gui.GetClientRect(window.screen.winfo_id())
            # Feed Explorer's CF_HDROP format through the registered TkDND callbacks.
            # No physical pointer input or visible desktop is needed.
            arrived = threading.Event()
            received = []
            def record(batch, _session, point, _focused):
                received.append((batch.files[0][0], batch.files[0][1].read(), point))
                arrived.set()
                return "SAVED"
            with tempfile.TemporaryDirectory() as folder, patch.object(DesktopDrop, "send", record):
                selected = Path(folder) / "测试 file.txt"
                selected.write_bytes(b"from Explorer")
                hwnd = window.screen.winfo_id()
                _, _, w, h = win32gui.GetClientRect(hwnd)
                x, y = win32gui.ClientToScreen(hwnd, (w // 2, h // 2))
                target = str(window.screen)
                enter = manager.tk.call("tkdnd::olednd::HandleDragEnter", target, ("CF_HDROP",), ("copy",),
                                        (), x, y, (15,), (str(selected),))
                assert enter == "copy", (enter, x, y, w, h, window.point(SimpleNamespace(x_root=x, y_root=y)),
                                         manager.tk.call("bind", target, "<<DropTargetTypes>>"), window.window.winfo_geometry(), window.window.state(), window.screen.winfo_geometry())
                drop = manager.tk.call("tkdnd::olednd::HandleDrop", target, (), x, y, "CF_HDROP", (str(selected),))
                assert drop == "copy" and arrived.wait(3), drop
                assert received[0][:2] == (selected.name, b"from Explorer")
                assert all(abs(v - .5) < .01 for v in received[0][2])
            window.close()
        finally:
            process.terminate()
            process.wait(timeout=10)
            manager.destroy()


def private_desktop(display=False):
    name = "GankTest" + uuid4().hex
    station = None
    if display:
        desk = win32service.CreateDesktop(name, 0, win32con.GENERIC_ALL, None)
    else:
        station = win32service.CreateWindowStation(name, 0, win32con.GENERIC_ALL, None)
        original = win32service.GetProcessWindowStation()
        station.SetProcessWindowStation()
        try:
            desk = win32service.CreateDesktop("test", 0, win32con.GENERIC_ALL, None)
        finally:
            original.SetProcessWindowStation()
    startup = win32process.STARTUPINFO()
    startup.lpDesktop = name if display else name + "\\test"
    temp = tempfile.TemporaryDirectory()
    errors = Path(temp.name) / "error.txt"
    command = subprocess.list2cmdline([sys.executable, __file__, "display" if display else name, str(errors)])
    try:
        proc, thread, _, _ = win32process.CreateProcess(None, command, None, None, False,
                                                       subprocess.CREATE_NO_WINDOW, None, str(ROOT), startup)
        try:
            if win32event.WaitForSingleObject(proc, 45000) != win32event.WAIT_OBJECT_0:
                win32process.TerminateProcess(proc, 1)
                raise TimeoutError("Native desktop test timed out")
            if win32process.GetExitCodeProcess(proc):
                raise RuntimeError(errors.read_text(encoding="utf8") if errors.exists() else "Native desktop test failed")
        finally:
            thread.Close()
            proc.Close()
    finally:
        desk.CloseDesktop()
        if station:
            station.CloseWindowStation()
        temp.cleanup()


if __name__ == "__main__":
    if len(sys.argv) == 3:
        try:
            exercise(sys.argv[1])
        except BaseException:
            import traceback
            Path(sys.argv[2]).write_text(traceback.format_exc(), encoding="utf8")
            raise
    else:
        private_desktop()
        private_desktop(display=True)
        print("PASS native SDL display, Explorer drop registration and isolated Windows text/image clipboard")
