"""Generate desktop-only tap entries from the published release checksums."""
import json
import re
import sys
from pathlib import Path

manifest = json.loads(Path(sys.argv[1]).read_text())
tap = Path(sys.argv[2])
version = manifest['version']
if not re.fullmatch(r'\d+\.\d+\.\d+', version):
    raise ValueError('Homebrew requires a stable version')
base = f'https://github.com/tinyrack-net/unum/releases/download/v{version}/unum-{version}-'


def digest(suffix):
    value = manifest['sha256'][f'unum-{version}-{suffix}']
    if not re.fullmatch('[a-f0-9]{64}', value):
        raise ValueError('Invalid SHA-256')
    return value


(tap / 'Casks').mkdir(exist_ok=True)
(tap / 'Formula').mkdir(exist_ok=True)
(tap / 'Casks/unum.rb').write_text(f'''cask "unum" do
  version "{version}"
  sha256 "{digest('darwin-arm64.dmg')}"

  url "{base}darwin-arm64.dmg"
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
