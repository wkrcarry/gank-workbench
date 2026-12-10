"""Gank Workbench for Windows x64."""
from pathlib import Path
import queue
import shutil
import threading
import tkinter as tk
from tkinter import filedialog, messagebox, simpledialog, ttk
import sys
from tkinterdnd2 import TkinterDnD
from desktop_window import DesktopWindow

from network import endpoint, observe, policy
from runtime import Session
from store import APP, DATA, RUNTIME, SCOPES, Lock, allocated, atomic_json, grant, load, new, validate, workspace


class Workbench:
    def __init__(self, root):
        self.root = root
        self.items = load()
        if not self.items:
            self.items.append(new())
        self.current = self.items[0]
        self.active = None
        self.desktop = None
        self.pending = False
        self.closing = False
        self.events = queue.Queue()
        self.controls = []
        root.title("Gank 工作台")
        root.geometry("810x535")
        root.minsize(735, 510)
        self.menubar = tk.Menu(root)
        cli = tk.Menu(self.menubar, tearoff=False)
        cli.add_command(label="导入项目副本…", command=lambda: self.invoke(self.launch, "import"))
        cli.add_command(label="导出项目副本…", command=lambda: self.invoke(self.launch, "export"))
        self.menubar.add_cascade(label="命令行", menu=cli)
        root.configure(menu=self.menubar)
        outer = ttk.Frame(root, padding=16)
        outer.pack(fill="both", expand=True)
        outer.columnconfigure(1, weight=1)
        outer.rowconfigure(0, weight=1)
        side = ttk.LabelFrame(outer, text="工作区", padding=8)
        side.grid(row=0, column=0, sticky="nsew", padx=(0, 14))
        self.list = tk.Listbox(side, width=20, exportselection=False, borderwidth=0, font=("Microsoft YaHei UI", 10))
        self.list.pack(fill="both", expand=True)
        self.list.bind("<<ListboxSelect>>", self.select)
        self.button(side, "新建工作区", self.create).pack(fill="x", pady=(8, 2))
        self.button(side, "删除所选工作区", self.delete).pack(fill="x")
        panel = ttk.Frame(outer)
        panel.grid(row=0, column=1, sticky="nsew")
        panel.columnconfigure(1, weight=1)
        self.fields = {}
        for row, (key, title) in enumerate([("name", "工作区名称"), ("hostname", "Linux 主机名"), ("cpus", "CPU 核数"),
                                             ("memory", "内存（MiB）"), ("proxy", "HTTP 代理")]):
            ttk.Label(panel, text=title).grid(row=row, column=0, sticky="w", padx=(0, 12), pady=3)
            var = self.fields[key] = tk.StringVar()
            edit = ttk.Entry(panel, textvariable=var)
            edit.grid(row=row, column=1, sticky="ew")
            self.controls.append(edit)
        rules = ttk.Frame(panel)
        rules.grid(row=5, column=1, sticky="w", pady=4)
        self.scope = tk.StringVar()
        self.combo = ttk.Combobox(rules, state="readonly", textvariable=self.scope, values=list(SCOPES.values()), width=16)
        self.combo.pack(side="left")
        self.fields["proxy"].trace_add("write", self.scope_changed)
        ttk.Label(panel, text="出口范围").grid(row=5, column=0, sticky="w")
        self.button(rules, "命令行出口规则", self.rebind).pack(side="left", padx=5)
        self.button(rules, "绑定桌面出口 IP", lambda: self.rebind(desktop=True)).pack(side="left")
        ttk.Label(panel, text="本机项目").grid(row=6, column=0, sticky="nw", pady=5)
        share = ttk.Frame(panel)
        share.grid(row=6, column=1, sticky="ew")
        self.project_text = tk.StringVar()
        ttk.Label(share, textvariable=self.project_text, wraplength=410).pack(anchor="w")
        row = ttk.Frame(share)
        row.pack(anchor="w")
        self.choose_button = self.button(row, "选择文件夹…", self.choose)
        self.choose_button.grid(row=0, column=0)
        self.access_button = self.button(row, "允许直接写入…", self.toggle_access)
        self.access_button.grid(row=0, column=1, padx=5)
        self.revoke_button = self.button(row, "取消共享", lambda: self.project(None))
        self.revoke_button.grid(row=0, column=2)
        self.clipboard = tk.BooleanVar()
        check = ttk.Checkbutton(share, text="桌面处于前台时同步文字和图片", variable=self.clipboard)
        check.pack(anchor="w")
        self.controls.append(check)
        actions = ttk.Frame(panel)
        actions.grid(row=7, column=0, columnspan=2, sticky="w", pady=(13, 4))
        self.button(actions, "保存设置", self.save_form).pack(side="left")
        self.button(actions, "打开 Claude 桌面版", lambda: self.launch("desktop")).pack(side="left", padx=5)
        self.button(actions, "Claude Code", lambda: self.launch("claude")).pack(side="left")
        self.button(actions, "Linux 终端", lambda: self.launch("shell")).pack(side="left", padx=5)
        util = ttk.Frame(panel)
        util.grid(row=8, column=0, columnspan=2, sticky="w", pady=4)
        self.stop_button = ttk.Button(util, text="停止沙盒", state="disabled", command=self.stop)
        self.stop_button.pack(side="left")
        self.browser_button = ttk.Button(util, text="客机登录浏览器", state="disabled", command=self.browser)
        self.browser_button.pack(side="left", padx=4)
        ttk.Button(util, text="查看磁盘占用", command=self.usage).pack(side="left", padx=5)
        self.status = tk.StringVar(value="就绪")
        ttk.Label(outer, textvariable=self.status, wraplength=740).grid(row=1, column=0, columnspan=2, sticky="ew", pady=(12, 0))
        self.refresh()
        self.root.protocol("WM_DELETE_WINDOW", self.close)
        self.root.after(120, self.poll)

    def invoke(self, command, *args):
        try:
            command(*args)
        except Exception as error:
            messagebox.showerror("Gank 工作台", str(error), parent=self.root)

    def button(self, parent, title, command):
        widget = ttk.Button(parent, text=title, command=lambda: self.invoke(command))
        self.controls.append(widget)
        return widget

    def persist(self):
        atomic_json(DATA / "workspaces.json", self.items)

    def scope_changed(self, *_):
        try:
            proxy = endpoint(self.fields["proxy"].get())
        except ValueError:
            return
        rule = self.current["rules"].get(proxy, {"scope": "country"})
        self.scope.set(SCOPES[rule["scope"]])

    def refresh(self):
        self.list.delete(0, tk.END)
        for spec in self.items:
            self.list.insert(tk.END, spec["name"])
        self.list.selection_set(self.items.index(self.current))
        self.clipboard.set(self.current["shareClipboard"])
        for key, var in self.fields.items():
            var.set(self.current[key])
        project = self.current["project"]
        self.choose_button.configure(text="更换文件夹…" if project else "选择文件夹…")
        if project:
            writable = project["access"] == "rw"
            access = "读写共享" if writable else "只读共享"
            self.project_text.set(f"{access}　{project['path']}\nDebian 路径　/mnt/host-project/{Path(project['path']).name}")
            self.access_button.configure(text="恢复只读" if writable else "允许直接写入…")
            self.access_button.grid()
            self.revoke_button.grid()
        else:
            self.project_text.set("未选择文件夹，可直接打开 Claude 桌面版。")
            self.access_button.grid_remove()
            self.revoke_button.grid_remove()
        self.scope_changed()

    def select(self, _):
        indices = self.list.curselection()
        if indices and not self.pending and not self.active:
            self.current = self.items[indices[0]]
            self.refresh()

    def save_form(self):
        values = {key: var.get().strip() for key, var in self.fields.items()}
        for key in ("cpus", "memory"):
            values[key] = int(values[key])
        changed = dict(self.current, **values, shareClipboard=self.clipboard.get())
        validate(changed)
        if changed["proxy"]:
            rule = changed["rules"].setdefault(changed["proxy"], {})
            rule["scope"] = next(k for k, v in SCOPES.items() if v == self.scope.get())
        self.current.update(changed)
        self.persist()
        self.refresh()
        self.status.set("工作区设置已保存。")

    def create(self):
        name = simpledialog.askstring("新建工作区", "工作区名称", parent=self.root)
        if name:
            spec = new(name.strip())
            validate(spec)
            self.items.append(spec)
            self.current = spec
            self.persist()
            self.refresh()

    def delete(self):
        spec = self.current
        if not messagebox.askyesno("删除工作区", f"删除「{spec['name']}」的设置和独立系统盘？共享的 Windows 项目会保留。", parent=self.root):
            return
        folder = workspace(spec)
        lock = Lock(folder / "session.lock")
        lock.close()
        # Removing the entry first leaves recoverable storage if cleanup is interrupted.
        self.items.remove(spec)
        if not self.items:
            self.items.append(new())
        self.current = self.items[0]
        self.persist()
        self.refresh()
        shutil.rmtree(folder)

    def project(self, value):
        self.save_form()
        self.current["project"] = value
        self.persist()
        self.refresh()

    def choose(self):
        folder = filedialog.askdirectory(title="选择要与 Debian 只读共享的本机文件夹", parent=self.root)
        if folder:
            self.project(grant(folder))

    def toggle_access(self):
        project = self.current["project"]
        if project["access"] == "rw":
            self.project(dict(project, access="ro"))
            return
        path = project["path"]
        if messagebox.askyesno("允许直接写入", f"允许 Debian 和 Claude 修改或删除此目录中的 Windows 原件？\n{path}",
                               default="no", parent=self.root):
            updated = grant(path, "rw")
            if updated["identity"] != project["identity"]:
                raise ValueError("共享目录已移动或被替换，请重新选择。")
            self.project(updated)

    def busy(self, value):
        for item in self.controls:
            item.configure(state="disabled" if value else "normal")
        self.combo.configure(state="disabled" if value else "readonly")
        self.menubar.entryconfigure("命令行", state="disabled" if value else "normal")
        self.list.configure(state="disabled" if value else "normal")
        self.stop_button.configure(state="normal" if value and self.active else "disabled")
        self.browser_button.configure(state="disabled")

    def rebind(self, desktop=False):
        self.save_form()
        spec = self.current
        proxy = spec["proxy"]
        if not proxy:
            raise ValueError("请先填写 HTTP 代理。")
        self.pending = True
        self.busy(True)
        self.status.set("正在预览代理出口…")
        rule = spec.setdefault("desktopRule", {"scope": "fixed"}) if desktop else spec["rules"][proxy]
        def sample():
            value = observe(RUNTIME / "exit-policy.exe", proxy, rule["scope"])
            policy(RUNTIME / "exit-policy.exe", value, rule["scope"])
            return value
        def preview():
            first = sample()
            def confirm():
                if self.closing:
                    return False
                old = (rule.get("anchor") or {}).get("ip", "尚未绑定")
                return messagebox.askyesno("重设出口基准", f"原基准 {old}\n新出口 {first['ip']} · {first['country']} {first['region']} {first['city']}\n确认后会再次检测并保存。", parent=self.root)
            answer = queue.Queue(1)
            self.events.put(("call", (confirm, answer)))
            if answer.get():
                second = sample()
                if first != second:
                    raise ValueError("确认期间出口发生变化，请重新预览。")
                rule["anchor"] = second
                self.persist()
                self.events.put(("status", "出口基准已更新。"))
        self.background(preview)

    def background(self, target):
        def work():
            try:
                target()
            except Exception as error:
                self.events.put(("error", str(error)))
            finally:
                self.events.put(("done", None))
        threading.Thread(target=work, daemon=False).start()

    def launch(self, mode):
        self.save_form()
        folder = None
        if mode in ("import", "export"):
            folder = filedialog.askdirectory(title="选择项目副本目录" if mode == "import" else "导出到新子目录", parent=self.root)
            if not folder:
                return
        self.active = Session(self.current, mode, lambda msg: self.events.put(("status", msg)),
                              self.persist, folder)
        if mode == "desktop":
            self.desktop = DesktopWindow(self.root, self.active)
        self.busy(True)
        self.background(self.active.run)

    def usage(self):
        folder = workspace(self.current)
        summary = [f"{title}  {allocated(path) / (1 << 30):.2f} GiB" for title, path in
                   (("应用及模板", APP), ("桌面系统盘", folder / "desktop.qcow2"),
                    ("命令行系统盘", folder / "cli.qcow2"), ("全部工作区", DATA / "workspaces"))]
        messagebox.showinfo("磁盘文件占用", "\n".join(summary), parent=self.root)

    def stop(self):
        if self.active:
            self.status.set("正在停止沙盒并写回系统盘…")
            self.active.stop()

    def browser(self):
        session = self.active
        if not session or not session.transport or not session.gate:
            return
        def launch():
            try:
                session.command("uid=$(id -u sandbox); runuser -u sandbox -- env HOME=/home/sandbox "
                                "DISPLAY=:0 XDG_RUNTIME_DIR=/run/user/$uid nohup chromium --disable-gpu "
                                "--user-data-dir=/run/user/$uid/login-browser --proxy-server=http://127.0.0.1:17895 "
                                "about:blank </dev/null >/dev/null 2>&1 &")
            except Exception as error:
                self.events.put(("error", str(error)))
        threading.Thread(target=launch, daemon=True).start()

    def close(self):
        self.closing = True
        if self.active or self.pending:
            self.stop()
        else:
            self.root.destroy()

    def poll(self):
        try:
            while True:
                kind, data = self.events.get_nowait()
                if kind == "call":
                    callback, output = data
                    output.put(callback())
                elif kind == "done":
                    if self.desktop:
                        self.desktop.close()
                        self.desktop = None
                    self.active = None
                    self.pending = False
                    self.busy(False)
                    if self.closing:
                        self.root.destroy()
                        return
                elif kind == "error":
                    self.status.set(data)
                    if not self.closing:
                        messagebox.showerror("Gank 工作台", data, parent=self.root)
                else:
                    self.status.set(data)
                    if self.desktop:
                        self.desktop.message.set(data)
                    if self.active and self.active.gate and data == "Linux 终端已就绪。":
                        self.browser_button.configure(state="normal")
        except queue.Empty:
            pass
        self.root.after(120, self.poll)


def main():
    root = TkinterDnD.Tk()
    root.withdraw()
    lock = None
    try:
        lock = Lock(DATA / "workbench.lock")
        app = Workbench(root)
        root.deiconify()
        if len(sys.argv) == 2 and sys.argv[1] in ("--desktop", "--claude", "--shell"):
            root.after(300, lambda: app.launch(sys.argv[1][2:]))
        root.mainloop()
    except Exception as error:
        messagebox.showerror("Gank 工作台", str(error), parent=root)
    finally:
        if lock:
            lock.close()


if __name__ == "__main__":
    main()
