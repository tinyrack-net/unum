"""Assemble the pinned CEF SDK and local executables in a fresh build directory."""
import plistlib
import shutil
import subprocess
from pathlib import Path


def bundle(parent, name, suffix, binary):
    app = parent / (name + '.app')
    contents = app / 'Contents'
    (contents / 'MacOS').mkdir(parents=True)
    (contents / 'Resources').mkdir()
    shutil.copy2(binary, contents / 'MacOS' / name)
    info = dict(CFBundleIdentifier='net.tinyrack.unum.browser' + suffix,
                CFBundleExecutable=name, CFBundleName=name, CFBundleVersion='1',
                CFBundleShortVersionString='1.0', CFBundlePackageType='APPL',
                LSMinimumSystemVersion='13.0', LSUIElement=True,
                NSHighResolutionCapable=True,
                NSPrincipalClass='NSApplication' if suffix else 'UnumBrowserApplication')
    (contents / 'Info.plist').write_bytes(plistlib.dumps(info))
    return contents


contents = bundle(Path('.'), 'Unum Browser', '', 'host')
for notice in ('LICENSE.txt', 'CREDITS.html'):
    shutil.copy2(Path('sdk') / notice, contents / 'Resources')
frameworks = contents / 'Frameworks'
frameworks.mkdir()
cef = Path('sdk/Release/Chromium Embedded Framework.framework')
subprocess.run(['/usr/bin/ditto', cef, frameworks / cef.name], check=True)
# Match CEF_HELPER_APP_SUFFIXES from cmake/cef_variables.cmake.
for kind in ('', 'Alerts', 'GPU', 'Plugin', 'Renderer'):
    name = 'Unum Browser Helper' + (f' ({kind})' if kind else '')
    suffix = '.helper' + ('.' + kind.lower() if kind else '')
    bundle(frameworks, name, suffix, 'helper')
