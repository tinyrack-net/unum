"""No real installer, application, user profile or network access."""
from pathlib import Path
import subprocess
import sys
import tempfile
import time

FIXTURE = r'''
use std::{env, fs, path::PathBuf, process};
fn main() {
    let args: Vec<_> = env::args().skip(1).collect();
    let base = env::current_exe().unwrap().parent().unwrap().to_owned();
    if args.iter().any(|s| s == "/VERYSILENT") {
        for flag in ["/NOCLOSEAPPLICATIONS", "/NORESTARTAPPLICATIONS", "/UNUMUPDATE=1", "/NORESTART"] {
            assert!(args.iter().any(|s| s == flag));
        }
        let root = PathBuf::from(args.last().unwrap().strip_prefix("/DIR=").unwrap());
        fs::write(root.join("data/version"), "new").unwrap();
        if base.join("fail").exists() { process::exit(2); }
        return;
    }
    let state = base.parent().unwrap();
    let version = fs::read_to_string(base.join("data/version")).unwrap();
    if version == "new" && state.join("crash").exists() { process::exit(3); }
    fs::write(state.join("launched"),format!("{version} {}",args.join(" "))).unwrap();
    if let Ok(ticket) = env::var("UNUM_CONFIRM_UPDATE") {
        fs::write(state.join(format!("started-{ticket}-{}",process::id())), "2.0.0").unwrap();
    }
}
'''


def wait_for(path):
    for _ in range(200):
        if path.exists():
            return
        time.sleep(.05)
    raise AssertionError(path)


def exercise(base, case):
    base.mkdir()
    helper = base / 'helper.exe'
    helper.write_bytes((base.parent / 'helper.exe').read_bytes())
    root = base / 'Unum & test'
    stage = base / '.unum-stage'
    stage.mkdir()
    setup = case.startswith('setup')
    for folder, label in [(root, 'old'), (stage / 'next', 'new')]:
        (folder / 'data').mkdir(parents=True)
        (folder / 'data/version').write_text(label)
        (folder / 'unum.exe').write_bytes((base.parent / 'fixture.exe').read_bytes())
        (folder / 'unum-updater.exe').touch()
        (folder / ('distribution.ini' if setup else 'portable.txt')).touch()
    if setup:
        (root / 'unum-files.txt').write_text('unum.exe\ndata/version\n')
        (base / 'setup.exe').write_bytes((root / 'unum.exe').read_bytes())
    if case == 'mixed':
        (root / 'notes.txt').touch()
    if 'crash' in case:
        (base / 'crash').touch()
    if case == 'setup-fail':
        (base / 'fail').touch()
    with subprocess.Popen([sys.executable, '-c', 'input()'], stdin=subprocess.PIPE) as parent:
        args = [helper, str(parent.pid), root, stage, '2.0.0', 'hidden' if setup else 'visible']
        if setup:
            args.append(base / 'setup.exe')
        updater = subprocess.Popen(args, cwd=base)
        try:
            wait_for(stage / ('rejected' if case == 'mixed' else 'ready'))
            assert not (base / 'launched').exists()
            assert (root / 'data/version').read_text() == 'old'
            if case == 'cancel':
                (stage / 'ready').unlink()
        finally:
            parent.communicate(b'\n', timeout=10)
    assert updater.wait(timeout=20) == (1 if case == 'mixed' else 0)
    if case in ('mixed', 'cancel'):
        assert not (base / 'launched').exists()
        assert (root / 'data/version').read_text() == 'old'
    else:
        wait_for(base / 'launched')
        expected = 'new' if case in ('setup', 'portable') else 'old'
        assert (base / 'launched').read_text() == expected + (' --hidden' if setup else ' ')
        if expected == 'new':
            assert 'confirmed' in (base / 'update.log').read_text()
        else:
            assert (base / 'failure').read_text() == ('install' if case == 'setup-fail' else 'restart')
    print(case, 'passed')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory(prefix='unum update ') as tmp:
        directory = Path(tmp)
        (directory / 'fixture.rs').write_text(FIXTURE)
        for name, source in [('fixture', directory / 'fixture.rs'),
                             ('helper', Path(__file__).resolve().parents[2] / 'native/windows_updater.rs')]:
            subprocess.run(['rustc', '--edition', '2024', '-C', 'target-feature=+crt-static', source,
                            '-o', directory / (name + '.exe')], check=True)
        for scenario in ['setup', 'portable', 'setup-fail', 'setup-crash', 'portable-crash', 'mixed', 'cancel']:
            exercise(directory / scenario, scenario)
