# /// script
# requires-python = ">=3.11"
# dependencies = ["playwright==1.66.1"]
# ///
"""uv run app/tool/capsule_storage.py — no server or network access required."""

from pathlib import Path
from runpy import run_path

from playwright.sync_api import sync_playwright

# Reuse the bridge harness, including the actual Dart WebView shell template.
bridge = run_path(str(Path(__file__).resolve().parents[2] / 'scripts/ui/capsule_refresh.py'))
probe = r"""
  if (self === top || self.origin !== 'null') throw Error('not opaque');
  for (const [target, keys] of [
    [window, ['localStorage', 'sessionStorage', 'indexedDB', 'caches', 'cookieStore', 'openDatabase',
              'webkitIndexedDB', 'webkitRequestFileSystem', 'webkitResolveLocalFileSystemURL']],
    [navigator, ['storage', 'storageBuckets', 'serviceWorker', 'webkitPersistentStorage', 'webkitTemporaryStorage']],
    [document, ['requestStorageAccess', 'requestStorageAccessFor']],
  ]) {
    for (const key of keys) {
      if (target[key] !== undefined || Reflect.deleteProperty(target, key)) throw Error(key);
    }
  }
  document.cookie = 'probe=1';
  if (document.cookie !== '') throw Error('cookie');
  // The opaque origin must deny native cookie access even without the shadow property.
  const cookie = Object.getOwnPropertyDescriptor(Document.prototype, 'cookie');
  try {
    cookie.set.call(document, 'probe=1');
    if (cookie.get.call(document)) throw Error('native cookie');
  } catch (e) { if (e.name !== 'SecurityError') throw e; }
"""
# Both harnesses wait for window.log, set by the original script after these checks.
bridge['PAGE']['js'] = probe + bridge['PAGE']['js']
with sync_playwright() as pw, pw.chromium.launch() as browser:
    bridge['bridge'](browser)
    bridge['native'](browser)
