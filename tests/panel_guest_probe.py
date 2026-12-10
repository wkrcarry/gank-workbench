"""Exercise the real Claude client and tint2 in a disposable, signed-out Debian session."""
from pathlib import Path
import os
import sys
import time

seed = Path(__file__).resolve().parent
sys.path[:0] = [str(wheel) for wheel in seed.glob('*.whl')]
from Xlib import X, Xatom, Xutil, display, error, protocol  # noqa: E402
from Xlib.ext import xtest  # noqa: E402

dpy = display.Display()
root = dpy.screen().root
claude_class = ('com.anthropic.claude', 'com.anthropic.Claude')
timeout_scale = float(os.environ.get('WORKBENCH_TEST_TIMEOUT_SCALE', '1'))


def wait_for(description, check, timeout=30):
    deadline = time.monotonic() + timeout * timeout_scale
    while time.monotonic() < deadline:
        try:
            result = check()
            if result:
                return result
        except error.BadWindow:
            pass  # Electron can discard a window between two X11 requests.
        time.sleep(.1)
    raise RuntimeError(f'Timed out waiting for {description}')


def root_windows(prop):
    value = root.get_full_property(dpy.intern_atom(prop), Xatom.WINDOW)
    return [dpy.create_resource_object('window', wid) for wid in value.value] if value else []


def claude_windows():
    return [w for w in root_windows('_NET_CLIENT_LIST')
            if w.get_wm_class() == claude_class and w.get_attributes().map_state == X.IsViewable]


def find_panel():
    # A dock can be managed by Openbox or be a direct override-redirect child.
    for window in root_windows('_NET_CLIENT_LIST') + root.query_tree().children:
        if any(name.lower() == 'tint2' for name in window.get_wm_class() or ()):
            if window.get_attributes().map_state == X.IsViewable:
                return window


def request(window, name, data):
    message = protocol.event.ClientMessage(window=window, client_type=dpy.intern_atom(name), data=(32, data))
    root.send_event(message, event_mask=X.SubstructureRedirectMask | X.SubstructureNotifyMask)
    dpy.sync()


def click(x, y):
    xtest.fake_input(dpy, X.MotionNotify, root=root, x=x, y=y)
    xtest.fake_input(dpy, X.ButtonPress, 1)
    xtest.fake_input(dpy, X.ButtonRelease, 1)
    dpy.sync()


def active_claude():
    for window in claude_windows():
        if window in root_windows('_NET_ACTIVE_WINDOW'):
            return window


panel = wait_for('the visible tint2 panel', find_panel)
window = wait_for('the signed-out Claude main window', active_claude)
origin = root.translate_coords(panel, 0, 0)
geometry = panel.get_geometry()
launcher = (origin.x + 24, origin.y + geometry.height // 2)

request(window, 'WM_CHANGE_STATE', [Xutil.IconicState, 0, 0, 0, 0])
wait_for('the original window to be minimized', lambda: window.get_wm_state().state == Xutil.IconicState)

# tint2 publishes the actual task button rectangle, including panel and display offsets.
task = wait_for('the Claude task button geometry', lambda: window.get_full_property(
    dpy.intern_atom('_NET_WM_ICON_GEOMETRY'), Xatom.CARDINAL))
x, y, width, height = task.value
assert x > launcher[0] and width > 0 and height > 0, f'Task button overlaps launcher: {task.value}'
click(x + width // 2, y + height // 2)
wait_for('the taskbar to restore and focus the original window', lambda: active_claude() == window)

assert claude_windows() == [window], 'Expected a single visible Claude window before closing it'
request(window, '_NET_CLOSE_WINDOW', [X.CurrentTime, 2, 0, 0, 0])
wait_for('the last Claude window to close', lambda: not claude_windows())
assert find_panel() == panel, 'Debian panel disappeared when the last Claude window closed'
click(*launcher)
wait_for('the launcher to reopen and focus Claude', active_claude, timeout=60)
assert find_panel() == panel, 'Desktop panel restarted during Claude relaunch'
print('QA-PANEL=restore,reopen', flush=True)
