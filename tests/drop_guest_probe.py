"""Runs as the ordinary Debian user in a disposable desktop with a local Chromium drop target."""
import json
import os
from pathlib import Path
import runpy
import subprocess
import sys
import tempfile
import time
import uuid

bridge = runpy.run_path(sys.argv[1] if len(sys.argv) > 1 else '/run/seed/desktop-drop.py')
timeout_scale = float(os.environ.get('WORKBENCH_TEST_TIMEOUT_SCALE', '1'))
X, Xatom, display = (bridge[key] for key in ('X', 'Xatom', 'display'))
dpy = display.Display()
root = dpy.screen().root

PAGE = '''<!doctype html><title>GankDropReady</title><body style="margin:0;height:100vh">
<script>
for (const event of ['dragenter','dragover','drop']) document.addEventListener(event, async e => {
  e.preventDefault();
  const accept = e.clientX < window.innerWidth / 2;
  e.dataTransfer.dropEffect = accept ? 'copy' : 'none';
  if (event === 'drop' && accept) {
    const files = Array.from(e.dataTransfer.files);
    document.title = 'Dropped ' + files.map(f => f.name).join('|');
    try {
      const items = await Promise.all(files.map(async f => f.name + ':' + await f.text()));
      document.title = 'GankReceived=' + items.join('|');
    } catch (err) { document.title = 'Drop read failed: ' + err; }
  }
});
</script></body>'''


def title(window):
    prop = window.get_full_property(dpy.intern_atom('_NET_WM_NAME'), dpy.intern_atom('UTF8_STRING'))
    return prop.value.decode() if prop else ''


def current_window():
    prop = root.get_full_property(dpy.intern_atom('_NET_ACTIVE_WINDOW'), Xatom.WINDOW)
    if prop and prop.value[0]:
        return dpy.create_resource_object('window', prop.value[0])


def send_fixture(scratch, position, attach=True):
    batch = scratch / str(uuid.uuid4())
    data = batch / 'files'
    data.mkdir(parents=True)
    for index in range(2):
        (data / str(index)).write_text('contents-' + str(index))
    names = ['资料 #1.txt', '资料 #1.txt']
    (batch / 'manifest.json').write_text(json.dumps(dict(x=position[0], y=position[1], names=names, attach=attach)))
    status = bridge['deliver'](batch)
    for index, name in enumerate(names):
        assert (bridge['INBOX'] / batch.name / str(index) / name).read_text() == 'contents-' + str(index)
    return status


def wait_for_title(prefix, timeout):
    deadline = time.monotonic() + timeout * timeout_scale
    while time.monotonic() < deadline:
        window = current_window()
        if window and title(window).startswith(prefix):
            return window
        time.sleep(.15)
    raise RuntimeError(f'Local DOM did not report {prefix}; last title: {title(window) if window else None!r}')


def request_batch(kind, position):
    batch = str(uuid.uuid4())
    print(f'QA-DROP-REQUEST={kind},{batch},{position[0]},{position[1]}', flush=True)
    return bridge['INBOX'] / batch


def wait_for_pointer(pointer, target):
    deadline = time.monotonic() + 12 * timeout_scale
    while pointer.resolve() != target and time.monotonic() < deadline:
        time.sleep(.05)
    assert pointer.resolve(strict=True) == target


# Chromium workers can briefly retain their profile after the browser exits. The VM is disposable.
with tempfile.TemporaryDirectory(prefix='gank-drop-qa-', ignore_cleanup_errors=True) as tmp:
    scratch = Path(tmp)
    page = scratch / 'target.html'
    page.write_text(PAGE)
    chrome = subprocess.Popen(['chromium', '--disable-gpu', '--disable-dev-shm-usage', '--no-first-run',
                               '--disable-background-networking', '--password-store=basic',
                               '--user-data-dir=' + str(scratch / 'profile'), '--app=' + page.as_uri()])
    try:
        window = wait_for_title('GankDropReady', 45)
        geometry = window.get_geometry()
        origin = root.translate_coords(window, 0, 0)
        screen = root.get_geometry()
        def point(fraction):
            return ((origin.x + geometry.width * fraction) / screen.width,
                    (origin.y + geometry.height * .7) / screen.height)
        accepted = point(.25)
        assert send_fixture(scratch, accepted) == 'SAVED', 'foreign window received the drop'
        # Only this offline fixture impersonates the WM_CLASS. Production accepts the actual Claude window.
        window.set_wm_class(*bridge['CLAUDE_CLASS'])
        dpy.sync()
        assert send_fixture(scratch, accepted, attach=False) == 'SAVED'
        # Ask the host harness to drop a batch through the running VM's actual read-only control share.
        original = request_batch('duplicate', accepted)
        received = title(wait_for_title('GankReceived=', 15))
        # Chromium may add " (1)" to duplicate display names. Both guest originals remain intact.
        assert received.startswith(('GankReceived=资料 #1.txt:contents-0|资料 #1.txt:contents-1',
                                    'GankReceived=资料 #1.txt:contents-0|资料 #1 (1).txt:contents-1')), received
        assert send_fixture(scratch, point(.75)) == 'SAVED', 'rejected DOM location reported success'
        latest = bridge['INBOX'] / 'latest'
        wait_for_pointer(latest, original)
        single = request_batch('single', accepted)
        wait_for_pointer(latest, single)
        assert (latest / '附件.pdf').read_bytes() == b'contents-0'
        assert (original / '1' / '资料 #1.txt').read_bytes() == b'contents-1'
        latest.unlink()
        latest.mkdir()
        (latest / 'keep').write_bytes(b'user data')
        last = request_batch('occupied', accepted)
        wait_for_pointer(Path('/run/gank-latest-drop'), last)
        assert (latest / 'keep').read_bytes() == b'user data' and not latest.is_symlink()
        assert (last / '附件.pdf').read_bytes() == b'contents-0'
        print('QA-DROP=content,duplicate-names,foreign-window,cancelled,declined-location,latest', flush=True)
    finally:
        chrome.terminate()
        chrome.wait(timeout=10)
