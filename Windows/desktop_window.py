"""Host QEMU's native SDL display in a file-drop target owned by the workbench."""
import threading
import tkinter as tk
from tkinter import ttk
import time

from tkinterdnd2 import COPY, DND_FILES, REFUSE_DROP
import win32con
import win32gui
import win32process

from clipboard_sync import ClipboardSync, WindowsClipboard
from desktop_drop import DesktopDrop


def display_point(point, client, guest):
    width, height = client
    if min(width, height, *guest) <= 0:
        return None
    scale = min(width / guest[0], height / guest[1])
    w, h = guest[0] * scale, guest[1] * scale
    x, y = (point[0] - (width - w) / 2) / w, (point[1] - (height - h) / 2) / h
    return (x, y) if 0 <= x <= 1 and 0 <= y <= 1 else None


class DesktopWindow:
    def __init__(self, root, session):
        self.session = session
        self.window = tk.Toplevel(root)
        self.window.title("Claude 桌面 · Debian")
        self.window.geometry("1024x680")
        self.window.protocol("WM_DELETE_WINDOW", session.stop)
        self.paused = False
        self.closed = False
        self.busy = threading.Lock()
        self.sdl = self.sync = None
        self.epoch, self.front = 0, False
        bar = ttk.Frame(self.window, padding=(8, 4))
        bar.pack(fill="x")
        self.message = tk.StringVar(value="正在启动 Debian…")
        ttk.Label(bar, textvariable=self.message).pack(side="left")
        if session.spec["shareClipboard"]:
            enabled = tk.BooleanVar(value=True)
            def toggle():
                self.paused = not enabled.get()
                self.epoch += 1
            ttk.Checkbutton(bar, text="同步剪贴板", variable=enabled, command=toggle).pack(side="right")
        self.screen = tk.Frame(self.window, bg="black", takefocus=False)
        self.screen.pack(fill="both", expand=True)
        self.screen.drop_target_register(DND_FILES)
        self.screen.dnd_bind("<<DropEnter>>", self.drag)
        self.screen.dnd_bind("<<DropPosition>>", self.drag)
        self.screen.dnd_bind("<<Drop:DND_Files>>", self.drop)
        self.screen.bind("<Configure>", self.resize)
        self.window.update_idletasks()
        self.top = win32gui.GetAncestor(self.screen.winfo_id(), win32con.GA_ROOT)
        self.timer = self.window.after(100, self.update)

    def is_front(self):
        foreground = win32gui.GetForegroundWindow()
        return bool(not self.closed and foreground and win32gui.GetAncestor(foreground, win32con.GA_ROOT) == self.top)

    def clip_token(self):
        if not self.paused and self.is_front() and not self.session.stop_requested.is_set():
            return self.epoch
        return None

    def embed(self):
        process = self.session.process
        if not process or process.poll() is not None:
            return
        matches = []
        def inspect(hwnd, _):
            if win32process.GetWindowThreadProcessId(hwnd)[1] == process.pid and win32gui.GetClassName(hwnd) == "SDL_app":
                matches.append(hwnd)
        win32gui.EnumWindows(inspect, None)
        if not matches:
            return
        hwnd = matches[0]
        # SDL handles regular input and drawing. Explorer drops belong to its parent.
        win32gui.DragAcceptFiles(hwnd, False)
        style = win32gui.GetWindowLong(hwnd, win32con.GWL_STYLE)
        style &= ~(win32con.WS_POPUP | win32con.WS_OVERLAPPEDWINDOW)
        win32gui.SetWindowLong(hwnd, win32con.GWL_STYLE, style | win32con.WS_CHILD)
        win32gui.SetParent(hwnd, self.screen.winfo_id())
        self.sdl = hwnd
        self.resize()

    def resize(self, event=None):
        self.epoch += 1
        if self.sdl and win32gui.IsWindow(self.sdl):
            _, _, w, h = win32gui.GetClientRect(self.screen.winfo_id())
            win32gui.SetWindowPos(self.sdl, 0, 0, 0, w, h, win32con.SWP_NOZORDER | win32con.SWP_NOACTIVATE |
                                  win32con.SWP_FRAMECHANGED)

    def update(self):
        if self.closed:
            return
        try:
            if not self.sdl:
                self.embed()
            front = self.is_front()
            if self.front and not front:
                self.epoch += 1
            self.front = front
            if self.sdl and self.session.desktop_size and self.session.spec["shareClipboard"] and self.sync is None:
                self.sync = ClipboardSync(self.session, WindowsClipboard(self.top), self.clip_token)
                threading.Thread(target=self.sync.run, daemon=True).start()
        finally:
            self.timer = self.window.after(100, self.update)

    def point(self, event):
        if not self.sdl or not self.session.desktop_size or self.session.stop_requested.is_set():
            return None
        hwnd = self.screen.winfo_id()
        x, y = win32gui.ScreenToClient(hwnd, (event.x_root, event.y_root))
        _, _, w, h = win32gui.GetClientRect(hwnd)
        return display_point((x, y), (w, h), self.session.desktop_size)

    def drag(self, event):
        return COPY if not self.busy.locked() and self.point(event) is not None else REFUSE_DROP

    def drop(self, event):
        point = self.point(event)
        if point is None or not self.busy.acquire(blocking=False):
            return REFUSE_DROP
        try:
            batch = DesktopDrop(self.window.tk.splitlist(event.data))
        except Exception as error:
            self.busy.release()
            self.message.set(str(error))
            return REFUSE_DROP
        self.window.lift()
        try:
            win32gui.SetForegroundWindow(self.top)
        except win32gui.error:
            pass
        epoch = self.epoch
        self.message.set("正在传入文件…")
        def focused():
            while self.epoch == epoch and not self.is_front() and time.monotonic() - batch.started < .75:
                time.sleep(.04)
            return self.epoch == epoch and self.is_front() and not self.session.stop_requested.is_set()
        def send():
            try:
                with batch:
                    status = batch.send(self.session, point, focused)
                self.session.report("Claude 已接收附件。" if status == "ACCEPTED"
                                    else "文件已保存，可在附件选择器打开 /run/gank-inbox/latest/。")
            except Exception as error:
                self.session.report(f"文件投递失败：{error}")
            finally:
                self.busy.release()
        threading.Thread(target=send, daemon=True).start()
        return COPY

    def close(self):
        self.closed = True
        if self.sync:
            self.sync.closed.set()
        self.window.after_cancel(self.timer)
        self.window.destroy()
