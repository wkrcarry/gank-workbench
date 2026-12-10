"""Exercise the Debian taskbar with real Claude windows and X11 file drops in offline Chromium."""
import argparse
import json
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import time

from smoke_desktop import DEFAULT_APP, DEFAULT_TEST_RUNNER, initialize_test_keyring
from smoke_desktop_network import bind_test_exit, local_proxy, trust_test_proxy


def exercise(runner, source, root):
    assets, state = root / 'DesktopLinux', root / 'state'
    subprocess.run(['cp', '-cR', source, assets], check=True)
    seed = assets / 'seed'
    for probe in ('panel_guest_probe.py', 'drop_guest_probe.py'):
        shutil.copyfile(Path(__file__).with_name(probe), seed / probe)
    initialize_test_keyring(seed)
    session = seed / 'session.sh'
    ready = 'echo \'[workbench] READY mode=desktop\''
    original = session.read_text()
    assert original.count(ready) == 1
    # Let PID 1 follow its real session lifetime while the probes manipulate the last window.
    probes = ('(as_user python3 /run/seed/panel_guest_probe.py && '
              'as_user python3 /run/seed/drop_guest_probe.py || echo QA-DESKTOP-PROBE-FAILED) &')
    session.write_text(original.replace(ready, ready + '\n' + probes))
    with local_proxy(root) as (endpoint, env, _, _):
        bind_test_exit(runner, state, assets, endpoint, env)
        trust_test_proxy(assets, root / 'cert/geo.pem')
        log = root / 'drop-test.log'
        with log.open('wb') as output:
            process = subprocess.Popen([runner, '--mode', 'desktop', '--clipboard', 'off', '--state', state, '--assets', assets,
                                        '--proxy', endpoint], stdout=output, stderr=subprocess.STDOUT, env=env)
        try:
            deadline = time.monotonic() + 240
            sent = set()
            while time.monotonic() < deadline and process.poll() is None:
                events = log.read_bytes()
                if b'QA-DESKTOP-PROBE-FAILED' in events:
                    break
                for kind, batch_id, x, y in re.findall(
                        rb'QA-DROP-REQUEST=(duplicate|single|occupied),([a-f0-9-]{36}),([\d.]+),([\d.]+)[\r\n]', events):
                    if batch_id in sent:
                        continue
                    control = state / (state / 'active').read_text().strip() / 'drops'
                    batch = batch_id.decode('ascii')
                    incoming = control / ('.' + batch)
                    files = incoming / 'files'
                    files.mkdir(parents=True)
                    names = ['资料 #1.txt'] * 2 if kind == b'duplicate' else ['附件.pdf']
                    for i in range(len(names)):
                        (files / str(i)).write_text('contents-' + str(i))
                    (incoming / 'manifest.json').write_text(json.dumps(dict(
                        x=float(x), y=float(y), names=names, attach=kind == b'duplicate')))
                    for file in [*files.iterdir(), incoming / 'manifest.json']:
                        file.chmod(0o644)
                    for folder in (files, incoming):
                        folder.chmod(0o755)
                    incoming.rename(control / batch)
                    sent.add(batch_id)
                if (len(sent) == 3 and b'QA-PANEL=restore,reopen' in events and
                        b'QA-DROP=content,duplicate-names,foreign-window,cancelled,declined-location,latest' in events):
                    print('PASS — taskbar restored the same Claude window and the launcher reopened the last closed window.')
                    print('PASS — Chromium received both files; latest switches batches and preserves guest files.')
                    return
                time.sleep(.5)
            raise RuntimeError('Guest desktop verification failed:\n' + log.read_bytes()[-6500:].decode(errors='replace'))
        finally:
            if process.poll() is None:
                subprocess.run([runner, 'stop', '--state', state], timeout=55, check=True)
                process.wait(timeout=15)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--runner', type=Path, default=DEFAULT_TEST_RUNNER)
    parser.add_argument('--assets', type=Path, default=DEFAULT_APP / 'Contents/Resources/DesktopLinux')
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix='gank-drop-qa-') as scratch:
        exercise(args.runner.resolve(), args.assets.resolve(), Path(scratch))
