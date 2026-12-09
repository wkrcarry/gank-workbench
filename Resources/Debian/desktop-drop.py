#!/usr/bin/env python3
"""Deliver user-selected files through Xdnd in the active Debian desktop session."""
import contextlib
import json
import math
import os
from pathlib import Path
import re
import select
import shutil
import stat
import sys
import tempfile
import time

# The two pinned, pure-Python wheels are bundled in the read-only application seed.
seed = Path(__file__).resolve().parent
sys.path[:0] = [str(seed / name) for name in
                ('python_xlib-0.33-py2.py3-none-any.whl', 'six-1.17.0-py2.py3-none-any.whl')]
from Xlib import X, Xatom, display, error, protocol  # noqa: E402

HOST_DROPS = Path('/run/workbench-drops')
INBOX = Path('/run/gank-inbox')
BATCH_LIMIT = 100 * 1024 ** 2
UUID = re.compile(r'[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}')
CLAUDE_CLASS = ('com.anthropic.claude', 'com.anthropic.Claude')


def read_request(directory):
    with (directory / 'manifest.json').open('rb') as manifest:
        raw = manifest.read(32769)
    if len(raw) > 32768:
        raise ValueError('oversized manifest')
    data = json.loads(raw)
    names = data['names']
    if not isinstance(names, list) or not 1 <= len(names) <= 16:
        raise ValueError('invalid file count')
    for name in names:
        if (not isinstance(name, str) or not name or name in ('.', '..') or '/' in name
                or '\0' in name or len(name.encode()) > 255):
            raise ValueError('invalid basename')
    position = (data['x'], data['y'])
    if not all(type(v) in (int, float) and math.isfinite(v) and 0 <= v <= 1 for v in position):
        raise ValueError('invalid position')
    attach = data.get('attach', True)
    if type(attach) is not bool:
        raise ValueError('invalid attachment request')
    return names, position, attach


def copy_files(directory, inbox, names):
    with contextlib.ExitStack() as files:
        sources = []
        for index in range(len(names)):
            fd = os.open(directory / 'files' / str(index), os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK)
            source = files.enter_context(os.fdopen(fd, 'rb'))
            info = os.fstat(fd)
            if not stat.S_ISREG(info.st_mode):
                raise ValueError('only regular files can be dropped')
            sources.append((source, info.st_size))
        total = sum(size for _, size in sources)
        with open('/proc/meminfo', encoding='ascii') as stats:
            available = next(int(line.split()[1]) * 1024 for line in stats if line.startswith('MemAvailable:'))
        if total > min(BATCH_LIMIT, shutil.disk_usage(inbox).free, available - 64 * 1024 ** 2):
            raise ValueError('insufficient space for the drop')
        dest = inbox / directory.name
        relative_paths = []
        with tempfile.TemporaryDirectory(prefix='.incoming-', dir=inbox) as staging:
            batch = Path(staging) / 'batch'
            batch.mkdir(mode=0o700)
            for index, ((source, size), name) in enumerate(zip(sources, names)):
                relative = Path(name)
                if names.count(name) > 1:
                    group = str(index)
                    while group in names:  # An ordinary file can itself be named "0".
                        group += '-'
                    (batch / group).mkdir(mode=0o700)
                    relative = Path(group) / name
                relative_paths.append(relative)
                with (batch / relative).open('xb') as out:
                    remaining = size
                    while remaining:
                        chunk = source.read(min(remaining, 1024 * 1024))
                        if not chunk:
                            raise ValueError('short file')
                        out.write(chunk)
                        remaining -= len(chunk)
                    if source.read(1):
                        raise ValueError('file grew during transfer')
            batch.rename(dest)
        return [dest / relative for relative in relative_paths]


def target_at(dpy, position):
    """Walk only the topmost window at the actual drop point, including WM frames."""
    screen = dpy.screen()
    root = screen.root
    geometry = root.get_geometry()
    x, y = (min(int(v * size), size - 1) for v, size in zip(position, (geometry.width, geometry.height)))
    active = root.get_full_property(dpy.intern_atom('_NET_ACTIVE_WINDOW'), Xatom.WINDOW)
    if not active or not active.value:
        return None
    window = root
    active_claude = False
    target = None
    for _ in range(32):
        child = window.translate_coords(root, x, y).child
        if not child:
            break
        window = child
        if window.id == active.value[0]:
            active_claude = window.get_wm_class() == CLAUDE_CLASS
        if active_claude:
            version = window.get_full_property(dpy.intern_atom('XdndAware'), Xatom.ATOM)
            if version and version.value and version.value[0] >= 3:
                target = (window, min(version.value[0], 5), x, y)
    return target


def next_event(dpy, deadline):
    if not dpy.pending_events():
        timeout = deadline - time.monotonic()
        if timeout <= 0 or not select.select([dpy], [], [], timeout)[0]:
            return None
    return dpy.next_event()


def drop(dpy, target, position, paths):
    if not target or target_at(dpy, position) != target:
        return False
    window, version, x, y = target
    atom = dpy.intern_atom
    selection, uri, copy = map(atom, ('XdndSelection', 'text/uri-list', 'XdndActionCopy'))
    if dpy.get_selection_owner(selection):
        return False  # A real guest drag is already in progress.
    source = dpy.screen().root.create_window(0, 0, 1, 1, 0, X.CopyFromParent,
                                               event_mask=X.PropertyChangeMask)
    # Use the X server timestamp of this change, not a clock from the host.
    source.change_property(atom('XdndAware'), Xatom.ATOM, 32, [5])
    dpy.flush()
    event = next_event(dpy, time.monotonic() + 2)
    if event is None or event.type != X.PropertyNotify:
        return False
    timestamp = event.time
    source.change_property(atom('XdndActionList'), Xatom.ATOM, 32, [copy])
    source.set_selection_owner(selection, timestamp)
    if dpy.get_selection_owner(selection) != source:
        return False
    receiver = window
    proxy = window.get_full_property(atom('XdndProxy'), Xatom.WINDOW)
    if proxy and proxy.value and proxy.value[0]:
        candidate = dpy.create_resource_object('window', proxy.value[0])
        check = candidate.get_full_property(atom('XdndProxy'), Xatom.WINDOW)
        if check and check.value and check.value[0] == candidate.id:
            receiver = candidate

    def send(kind, *fields):
        receiver.send_event(protocol.event.ClientMessage(window=window, client_type=atom(kind),
                            data=(32, [source.id, *fields])))
        dpy.flush()

    targets, status, finished = map(atom, ('TARGETS', 'XdndStatus', 'XdndFinished'))
    payload = (''.join(path.as_uri() + '\r\n' for path in paths)).encode('ascii')
    send('XdndEnter', version << 24, uri, 0, 0)
    send('XdndPosition', 0, (x << 16) | y, timestamp, copy)
    dropped = delivered = False
    deadline = time.monotonic() + 8
    hover_deadline = time.monotonic() + 1.2
    try:
        while time.monotonic() < deadline:
            event = next_event(dpy, deadline)
            if event is None or event.type == X.SelectionClear:
                break
            if event.type == X.SelectionRequest and event.selection == selection:
                prop = event.property or event.target
                if event.target == uri:
                    event.requestor.change_property(prop, uri, 8, payload)
                    delivered = True
                elif event.target == targets:
                    event.requestor.change_property(prop, Xatom.ATOM, 32, [uri, targets])
                else:
                    prop = X.NONE
                event.requestor.send_event(protocol.event.SelectionNotify(time=event.time,
                    requestor=event.requestor, selection=selection, target=event.target, property=prop))
                dpy.flush()
            if event.type != X.ClientMessage or event.window != source:
                continue
            fmt, values = event.data
            if fmt != 32 or values[0] not in (receiver.id, window.id):
                continue
            if event.client_type == status and not dropped:
                if target_at(dpy, position) != target:
                    break
                if not values[1] & 1 or values[4] != copy:
                    # Chromium's renderer negotiates the DOM drop effect asynchronously.
                    if time.monotonic() >= hover_deadline:
                        break
                    time.sleep(.08)
                    send('XdndPosition', 0, (x << 16) | y, timestamp, copy)
                    continue
                send('XdndDrop', 0, timestamp, 0, 0)
                dropped = True
            elif event.client_type == finished and dropped:
                return delivered and (version < 5 or bool(values[1] & 1 and values[2] == copy))
        return False
    finally:
        if not dropped:
            send('XdndLeave', 0, 0, 0, 0)


def deliver(directory):
    names, position, attach = read_request(directory)
    with contextlib.ExitStack() as session:
        target = None
        if attach:
            try:
                dpy = display.Display()
                session.callback(dpy.close)
                target = target_at(dpy, position)
            except (OSError, error.XError, error.DisplayError, error.ConnectionClosedError):
                pass
        paths = copy_files(directory, INBOX, names)
        if target:
            try:
                if drop(dpy, target, position, paths):
                    return 'ACCEPTED'
            except (OSError, error.XError, error.DisplayError, error.ConnectionClosedError):
                pass
        return 'SAVED'


def main():
    os.umask(0o077)
    processed = set()
    while True:
        pending = {item.name for item in HOST_DROPS.iterdir() if UUID.fullmatch(item.name)}
        processed.intersection_update(pending)
        for name in sorted(pending - processed):
            try:
                result = deliver(HOST_DROPS / name)
            except (OSError, ValueError, KeyError, TypeError):
                result = 'FAILED'
            print(name, result, flush=True)
            processed.add(name)
        time.sleep(.25)


if __name__ == '__main__':
    main()
