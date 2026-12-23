"""Generate only complete desktop tap entries from a verified release snapshot."""
import hashlib
import json
from pathlib import Path
import re
import sys


DARWIN = 'darwin-arm64.dmg'
LINUX = ('linux-amd64.AppImage', 'linux-arm64.AppImage')


def assets(release):
    if release['draft'] or release['prerelease'] or not re.fullmatch(
            r'v[0-9]+\.[0-9]+\.[0-9]+', release['tag_name']):
        raise ValueError('Homebrew requires a published stable version')
    return {a['name']: a['digest'] for a in release['assets'] if a['state'] == 'uploaded'}


def current(snapshot, latest):
    if (snapshot['id'], snapshot['tag_name']) != (latest['id'], latest['tag_name']):
        return False
    now = assets(latest)
    return all(now.get(name) == digest for name, digest in assets(snapshot).items())


def generate(release, raw, tap):
    uploaded = assets(release)
    if uploaded.get('release.json') != 'sha256:' + hashlib.sha256(raw).hexdigest():
        raise ValueError('Invalid release manifest digest')
    manifest = json.loads(raw)
    version = manifest['version']
    if release['tag_name'] != 'v' + version:
        raise ValueError('Release version mismatch')
    hashes = manifest['sha256']
    if not hashes:
        raise ValueError('Empty release manifest')
    for name, digest in hashes.items():
        if not re.fullmatch('[a-f0-9]{64}', digest) or uploaded.get(name) != 'sha256:' + digest:
            raise ValueError(f'Asset digest mismatch: {name}')

    prefix = f'unum-{version}-'
    base = f'https://github.com/tinyrack-net/unum/releases/download/v{version}/{prefix}'

    def digest(suffix):
        return hashes[prefix + suffix]

    if prefix + DARWIN in hashes:
        (tap / 'Casks').mkdir(parents=True, exist_ok=True)
        (tap / 'Casks/unum.rb').write_text(f'''cask "unum" do
  version "{version}"
  sha256 "{digest(DARWIN)}"

  url "{base}{DARWIN}"
  name "Unum"
  desc "Personal AI assistant with an optional local server"
  homepage "https://github.com/tinyrack-net/unum"

  depends_on arch: :arm64
  depends_on macos: :monterey

  app "Unum.app"

  postflight_steps do
    run "/usr/bin/xattr", args: ["-w", "net.tinyrack.unum.distribution", "homebrew", "{{{{appdir}}}}/Unum.app"]
  end
end
''')
    if all(prefix + suffix in hashes for suffix in LINUX):
        (tap / 'Formula').mkdir(parents=True, exist_ok=True)
        (tap / 'Formula/unum.rb').write_text(f'''class Unum < Formula
  desc "Personal AI assistant with an optional local server"
  homepage "https://github.com/tinyrack-net/unum"
  version "{version}"

  on_intel do
    url "{base}linux-amd64.AppImage", using: :nounzip
    sha256 "{digest('linux-amd64.AppImage')}"
  end
  on_arm do
    url "{base}linux-arm64.AppImage", using: :nounzip
    sha256 "{digest('linux-arm64.AppImage')}"
  end

  depends_on :linux

  def install
    image = Dir["*.AppImage"].fetch(0)
    chmod 0755, image
    system "./#{{image}}", "--appimage-extract"
    libexec.install Dir["squashfs-root/usr/*"]
    bin.install_symlink libexec/"unum"
  end

  def caveats
    "Requires a graphical session with GTK 3. Use brew upgrade to update Unum."
  end

  test do
    assert_path_exists libexec/"web/index.html"
    system libexec/"unum-server", "--version"
    system libexec/"envd", "--version"
  end
end
''')


if __name__ == '__main__':
    snapshot = json.loads(Path(sys.argv[1]).read_bytes())
    if sys.argv[2] == '--current':
        latest = json.loads(Path(sys.argv[3]).read_bytes())
        print('current' if current(snapshot, latest) else 'stale')
    else:
        generate(snapshot, Path(sys.argv[2]).read_bytes(), Path(sys.argv[3]))
