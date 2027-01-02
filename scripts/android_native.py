"""Native Android leaf for an isolated stack and an already running unum_test AVD."""

import os
from pathlib import Path
import re
import secrets
import shutil
import subprocess
import sys
import tempfile
import time
import xml.etree.ElementTree as ET

from verify_host import native
from verify_lock import file_lock


PACKAGE = 'net.tinyrack.unum'
AVD = 'unum_test'
SHOTS = {
    'capsule-android': 'native capsule round trip',
    'files-page': 'android collections: continued',
    'files-selected': 'android collections: selected',
    **{f'pills-{s}': f'android pills: {s}' for s in 'foreground queue agents keyboard stopped'.split()},
    **{f'turn-{s}': f'android turns: {s}' for s in 'initial sent other returned history newchat fling alpha beta updated after-report deep deep-return'.split()},
}
DIAGNOSTIC = re.compile(
    r'All tests passed|Some tests failed|android turns|android collections|android pills|android location|Expected|Actual|'
    r'SemanticsHandle|reason|Exception|finder|native capsule|Native Capsule|resource sync|package:unum_app|integration_test.*dart',
    re.I,
)


def inputs(env):
    match = re.fullmatch(r'http://127\.0\.0\.1:([1-9][0-9]{0,4})/?', env.get('BASE', ''))
    if not match or int(match[1]) > 65535:
        raise ValueError('Expected BASE=http://127.0.0.1:<isolated port>')
    out = Path(env.get('OUT', ''))
    if not out.is_absolute() or out.is_symlink() or '..' in out.parts:
        raise ValueError('Expected a private absolute OUT directory')
    out.mkdir(parents=True, exist_ok=True)
    if any(out.iterdir()):
        raise ValueError('Android requires a fresh OUT directory')
    return match[1], out


def sdk_adb(env, platform):
    sdk = env.get('ANDROID_HOME') or env.get('ANDROID_SDK_ROOT')
    if sdk:
        root = Path(sdk)
    elif platform == 'win32':
        root = Path(env.get('LOCALAPPDATA', '')) / 'Android/Sdk'
    elif platform == 'darwin':
        root = Path.home() / 'Library/Android/sdk'
    else:
        root = Path.home() / 'Android/Sdk'
    adb = root / 'platform-tools' / ('adb.exe' if platform == 'win32' else 'adb')
    if not adb.is_absolute() or not adb.is_file():
        raise RuntimeError('Set ANDROID_HOME to a native Android SDK with platform-tools')
    return adb


def build(app, port, abi, env):
    # No shared app/build, local.properties or generated registrants, even
    # when the parent already holds the worktree Flutter lease for --full.
    sources = subprocess.check_output(['git', 'ls-files', '-z', '--cached', '--others',
                                       '--exclude-standard', '--', 'app'], timeout=30)
    for raw in sources.split(b'\0'):
        if not raw:
            continue
        source = Path(os.fsdecode(raw))
        if not source.exists() and not source.is_symlink():
            continue  # tracked, locally deleted
        if source.is_symlink() or not source.resolve().is_relative_to(Path('app').resolve()):
            raise ValueError(f'Unsafe Android build input: {source}')
        target = app / source.relative_to('app')
        target.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(source, target)
    apk = app / 'build/app/outputs/flutter-apk/app-play-debug.apk'
    if apk.exists():
        raise RuntimeError('APK already present in source snapshot')
    with (app / 'android/gradle.properties').open('a', encoding='utf-8') as props:
        # A shared daemon can retain java.io.tmpdir from a previous, already
        # expired isolated run. Scope both compilers to this snapshot only.
        props.write('\nandroid.builder.sdkDownload=false\norg.gradle.daemon=false\n'
                    'kotlin.compiler.execution.strategy=in-process\n')
    for args in [
        ['pub', 'get', '--enforce-lockfile'],
        ['build', 'apk', '--no-pub', '--flavor', 'play', '--debug', '--target-platform', abi,
         '-t', 'integration_test/android_test.dart', f'--dart-define=UNUM_TEST_BASE=http://10.0.2.2:{port}'],
    ]:
        argv, extra = native(['flutter', *args])
        subprocess.run(argv, cwd=app, env={**env, **extra}, check=True, timeout=1200)
    if not apk.is_file() or not apk.stat().st_size:
        raise RuntimeError('Flutter did not produce the play debug APK')
    return apk


class Emulator:
    def __init__(self, adb, env):
        self.adb = str(adb)
        self.env = env
        matches = []
        devices = self._run('devices', '-l').decode().splitlines()
        for row in devices:
            match = re.fullmatch(r'(emulator-[0-9]+)\s+device\s+.*\btransport_id:([0-9]+)\s*', row)
            if match and self._dedicated(match[1]):
                matches.append(match.groups())
        if len(matches) != 1:
            raise RuntimeError('Start and authorize exactly one dedicated unum_test emulator with recent platform-tools')
        self.serial, self.transport = matches[0]

    def _run(self, *args, timeout=15):
        return subprocess.run([self.adb, *args], check=True, env=self.env, timeout=timeout,
                              stdout=subprocess.PIPE).stdout

    def _dedicated(self, serial):
        # Windows adb may translate the emulator console's CRLF a second time.
        reply = self._run('-s', serial, 'emu', 'avd', 'name')
        return reply.replace(b'\r\r\n', b'\r\n').splitlines() == [AVD.encode(), b'OK']

    def run(self, *args, timeout=15):
        # The console requires the emulator serial. Pin all ADB services to
        # the original transport, which cannot silently follow a port reuse.
        if not self._dedicated(self.serial):
            raise RuntimeError('Lost dedicated unum_test emulator; refusing device operation')
        if self._run('-t', self.transport, 'get-serialno').strip() != self.serial.encode():
            raise RuntimeError('Android emulator transport changed')
        if args[0] == 'emu':
            return self._run('-s', self.serial, *args, timeout=timeout)
        return self._run('-t', self.transport, *args, timeout=timeout)

    def shell(self, *args, timeout=15):
        return self.run('shell', *args, timeout=timeout).decode(errors='replace').strip()

    def _gboard_handwriting_off(self):
        # On API 36 the secure key can remain unset when Gboard's own switch
        # changes. Require positive evidence on the visible settings page at
        # both preflights; an unset key or an editor capability is not proof.
        package = 'com.google.android.inputmethod.latin'
        if self.shell('settings', 'get', 'secure', 'default_input_method').split('/')[0] != package:
            return False
        raw = self.run('exec-out', 'uiautomator', 'dump', '/dev/tty')
        xml, end, _ = raw.partition(b'</hierarchy>')
        if not end:
            return False
        try:
            root = ET.fromstring(xml + end)
        except ET.ParseError:
            return False
        labels = root.findall(".//node[@text='Use stylus to write in text fields']")
        switches = root.findall(".//node[@checkable='true']")
        if len(labels) != 1 or len(switches) != 1:
            return False
        label, switch = labels[0], switches[0]
        return (all(n.get('package') == package and n.get('enabled') == 'true' for n in (label, switch))
                and switch.get('class') == 'android.widget.Switch' and switch.get('checked') == 'false'
                and any(label in list(row.iter()) and switch in list(row.iter())
                        for row in root.findall(".//node[@class='android.widget.LinearLayout']")))

    def ready(self):
        if (self.shell('getprop', 'ro.kernel.qemu') != '1' or
                self.shell('getprop', 'sys.boot_completed') != '1' or
                self.shell('am', 'get-current-user') != '0'):
            raise RuntimeError('Boot and unlock unum_test with its primary test profile (user 0)')
        if self.shell('cmd', 'location', 'is-location-enabled') != 'true':
            raise RuntimeError('Enable location manually on unum_test before testing')
        handwriting = self.shell('settings', 'get', 'secure', 'stylus_handwriting_enabled')
        if handwriting != '0' and not (handwriting == 'null' and self._gboard_handwriting_off()):
            raise RuntimeError('Dock keyboard and disable stylus handwriting on unum_test; '
                               'if the system key is unset keep Gboard Write in text fields open')
        abi = self.shell('getprop', 'ro.product.cpu.abi')
        if abi not in ('arm64-v8a', 'x86_64'):
            raise RuntimeError('Use an arm64 or x86_64 unum_test AVD')
        return 'android-arm64' if abi == 'arm64-v8a' else 'android-x64'

    def permissions(self):
        package = self.shell('dumpsys', 'package', PACKAGE)
        user = re.search(r'(?ms)^ +User 0:.*?(?=^ +User \d+:|^\S|\Z)', package)
        for level in ('COARSE', 'FINE'):
            if not user or not re.search(rf'android\.permission\.ACCESS_{level}_LOCATION: granted=true\b', user[0]):
                raise RuntimeError('Grant Unum precise while-in-use location manually on unum_test and rerun')


def focus(device):
    # Query the display focus only, not every window and its debug state.
    window = device.shell('dumpsys', 'window', 'displays')
    lines = [line for line in window.splitlines() if 'mCurrentFocus=' in line]
    if any('permissioncontroller' in line or 'com.google.android.gms' in line for line in lines):
        raise RuntimeError('Resolve the system prompt manually on unum_test and rerun')
    return len(lines) == 1 and f' {PACKAGE}/' in lines[0]


def capture(device, path):
    if not focus(device):
        raise RuntimeError(f'Unum not focused for {path.name}; unlock and check unum_test')
    image = device.run('exec-out', 'screencap', '-p')
    if not focus(device) or not image.startswith(b'\x89PNG\r\n\x1a\n') or not image.endswith(b'IEND\xaeB`\x82'):
        raise RuntimeError(f'Invalid or unfocused screenshot: {path.name}')
    with path.open('xb') as handle:
        handle.write(image)
    print(f'android screenshot: {path}', flush=True)


def observe(device, out, marker, pid):
    # A unique boundary instead of clearing shared buffers. Both the launch
    # marker and the app PID must match, even if Android recycles a PID.
    previous = []
    remaining = SHOTS.copy()
    # The location scenario follows 21 screenshot windows, and has a separate
    # 60 s device response budget. Grant that phase time once, never per poll.
    deadline = time.monotonic() + 120
    location = False
    while time.monotonic() < deadline:
        tick = time.monotonic()
        if device.run('emu', 'geo', 'fix', '126.978', '37.5665').strip() != b'OK':
            raise RuntimeError('Mock GPS failed on unum_test')
        data = device.run('logcat', '-b', 'main', '-d', '-v', 'brief', '-s', 'UnumRun:I', 'flutter:I')
        boundary = re.search(rf'(?m)^I/UnumRun *\( *\d+\): {marker}\r?$', data.decode(errors='replace'))
        if not boundary:
            raise RuntimeError('Android logcat run boundary missing or expired')
        lines = re.findall(rf'(?m)^[IWEF]/flutter *\( *{pid}\): (.*)', boundary.string[boundary.end():])
        if lines[:len(previous)] != previous:
            raise RuntimeError('Android log stream changed')
        fresh = '\n'.join(lines[len(previous):])
        previous = lines
        for line in fresh.splitlines():
            if DIAGNOSTIC.search(line):
                print(line, flush=True)
        if not location and not remaining and 'android pills: passed' in fresh:
            location = True
            deadline = max(deadline, time.monotonic() + 80)
        if 'Some tests failed' in fresh:
            raise RuntimeError('Android integration tests failed')
        pending = [name for name, text in remaining.items()
                   if any(line.rstrip().endswith(text) for line in fresh.splitlines())]
        if len(pending) > 1:
            raise RuntimeError(f'Missed Android screenshot windows: {pending}')
        for name in pending:
            capture(device, out / f'{name}.png')
            del remaining[name]
        if 'All tests passed' in fresh:
            if time.monotonic() >= deadline:
                break
            if remaining or not any('resource sync:' in line for line in lines):
                raise RuntimeError(f'Incomplete Android evidence (resource sync or shots: {list(remaining)})')
            return
        if not pending:
            focus(device)  # detect prompts without opening an accessibility session
        time.sleep(max(0, tick + 0.5 - time.monotonic()))
    raise RuntimeError('No Android test result within the phase deadline; check permissions and prompts on unum_test')


def exercise(device, apk, out):
    result = device.run('install', '-r', '--user', '0', str(apk), timeout=120)
    if result.strip().splitlines()[-1:] != [b'Success']:
        raise RuntimeError('Failed to install play debug APK on unum_test')
    device.permissions()
    device.shell('am', 'force-stop', '--user', '0', PACKAGE)
    marker = secrets.token_hex(16)
    device.shell('log', '-p', 'i', '-t', 'UnumRun', marker)
    try:
        launch = device.shell('am', 'start', '-W', '--user', '0', '-n', f'{PACKAGE}/.MainActivity', timeout=45)
        # am -W may time out waiting for a cold Flutter first frame. Never
        # launch twice. Continue only with the original foreground process;
        # observe still requires the launch marker, PID and all screenshots.
        status = re.search(r'(?m)^Status:[ \t]+([A-Za-z_-]+)\s*$', launch)
        if not status or status[1] not in ('ok', 'timeout') or 'Error' in launch:
            raise RuntimeError('Could not start Unum on unum_test')
        pid = device.shell('pidof', PACKAGE)
        if not re.fullmatch('[1-9][0-9]*', pid):
            raise RuntimeError('Expected one running Unum process')
        if status[1] == 'timeout':
            deadline = time.monotonic() + 15
            while not focus(device):
                if time.monotonic() >= deadline:
                    raise RuntimeError('Timed out waiting for Unum focus on unum_test')
                time.sleep(0.25)
                if device.shell('pidof', PACKAGE) != pid:
                    raise RuntimeError('Test process changed while waiting for focus')
            print('Cold first frame: checking the same foreground test process', flush=True)
        observe(device, out, marker, pid)
    finally:
        device.shell('am', 'force-stop', '--user', '0', PACKAGE)


def main():
    port, out = inputs(os.environ)
    adb = sdk_adb(os.environ, sys.platform)
    env = {k: v for k, v in os.environ.items() if not k.startswith(('ADB_', 'ANDROID_ADB_'))
           and k != 'ANDROID_SERIAL'}
    env.update(ANDROID_HOME=str(adb.parents[1]), ANDROID_SDK_ROOT=str(adb.parents[1]))
    with file_lock(Path.home() / '.unum-test/unum_test.lock', timeout=600):
        device = Emulator(adb, env)
        abi = device.ready()
        with tempfile.TemporaryDirectory(prefix='unum-android-') as directory:
            apk = build(Path(directory) / 'app', port, abi, dict(env, ANDROID_SERIAL=device.serial))
            if device.ready() != abi:
                raise RuntimeError('AVD changed during build')
            exercise(device, apk, out)
    print('ok   android test')


if __name__ == '__main__':
    try:
        main()
    except (OSError, ValueError, RuntimeError, subprocess.SubprocessError) as exc:
        sys.exit(f'FAIL android test: {exc}')
