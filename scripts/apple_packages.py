"""Prime a worktree-local PDFium cache if Xcode stalls resolving Swift packages.

After flutter pub get --enforce-lockfile, run this from the repository root
with either macos or ios, then repeat the usual Flutter build.
"""
import argparse
import hashlib
import json
from pathlib import Path
import re
import subprocess
import tempfile
from urllib.parse import urljoin, urlparse
from urllib.request import url2pathname


APP = Path(__file__).resolve().parents[1] / 'app'


def pdfium(config):
    packages = json.loads(config.read_text(encoding='utf-8'))['packages']
    package, = (p for p in packages if p['name'] == 'pdfium_flutter')
    uri = urlparse(urljoin(config.resolve().as_uri(), package['rootUri']))
    if uri.scheme != 'file' or uri.netloc:
        raise ValueError('Expected a local Flutter package')
    manifest = Path(url2pathname(uri.path)) / 'darwin/pdfium_flutter/Package.swift'
    source = manifest.read_text(encoding='utf-8')
    url, = re.findall(r'url:\s*"(https://github\.com/espresso3389/pdfium-xcframework/releases/download/[\w.-]+/[\w.-]+\.zip)"', source)
    digest, = re.findall(r'checksum:\s*"([a-f0-9]{64})"', source)
    return url, digest


def prime(cache, url, digest):
    # SwiftPM's artifact cache key is the URL with punctuation replaced by '_'.
    folder = cache / 'artifacts'
    folder.mkdir(parents=True, exist_ok=True)
    artifact = folder / re.sub('[^A-Za-z0-9_]', '_', url)
    if artifact.exists():
        if hashlib.sha256(artifact.read_bytes()).hexdigest() != digest:
            raise ValueError('Cached PDFium checksum mismatch')
        return
    with tempfile.TemporaryDirectory(dir=folder) as tmp:
        archive = Path(tmp) / 'PDFium.zip'
        subprocess.run(['curl', '-q', '--fail', '--silent', '--show-error', '--location',
                        '--proto', '=https', '--proto-redir', '=https', '--max-time', '120',
                        '--output', archive, url], check=True)
        if hashlib.sha256(archive.read_bytes()).hexdigest() != digest:
            raise ValueError('Downloaded PDFium checksum mismatch')
        archive.rename(artifact)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('platform', choices=['macos', 'ios'])
    platform = parser.parse_args().platform
    url, digest = pdfium(APP / '.dart_tool/package_config.json')
    cache = APP / 'build/swiftpm-cache' / digest
    prime(cache, url, digest)
    args = ['xcodebuild', '-resolvePackageDependencies', '-workspace',
            APP / platform / 'Runner.xcworkspace', '-scheme', 'Runner',
            '-clonedSourcePackagesDirPath', APP / 'build' / platform / 'SourcePackages',
            '-packageCachePath', cache, '-skipPackageUpdates']
    if platform == 'ios':
        args.append('-disableAutomaticPackageResolution')
    subprocess.run(args, cwd=APP, check=True, timeout=240)


if __name__ == '__main__':
    main()
