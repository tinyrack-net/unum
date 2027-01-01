"""Prepare only the public Android resources consumed by FirebaseOptions.fromResource."""
import json
import os
import re
import shutil
import subprocess
import sys
from pathlib import Path
from xml.etree import ElementTree as ET


PACKAGE = 'net.tinyrack.unum'
PROJECT = 'unum-connect-production'
RESOURCE = Path('app/android/app/src/fcm/res/values/unum_firebase.xml')
OUTPUT = Path('app/build/app/outputs/flutter-apk')


def resources(raw):
    config = json.loads(raw)
    if set(config) - {'project_info', 'client', 'configuration_version'}:
        raise ValueError
    info = config['project_info']
    sender = info['project_number']
    if info['project_id'] != PROJECT or not re.fullmatch(r'[1-9][0-9]{0,19}', sender):
        raise ValueError
    client, = (c for c in config['client']
               if c['client_info'].get('android_client_info', {}).get('package_name') == PACKAGE)
    app = client['client_info']['mobilesdk_app_id']
    entry, = client['api_key']
    key = entry['current_key']
    if not re.fullmatch(r'1:' + sender + r':android:[0-9a-f]+', app) or not re.fullmatch(r'AIza[\w-]{35}', key, re.ASCII):
        raise ValueError
    root = ET.Element('resources')
    for name, value in [('google_app_id', app), ('google_api_key', key),
                        ('gcm_defaultSenderId', sender), ('project_id', PROJECT)]:
        ET.SubElement(root, 'string', name=name, translatable='false').text = value
    return ET.tostring(root)


def prepare(raw, path):
    try:
        data = resources(raw)
    except (ValueError, TypeError, KeyError, AttributeError, RecursionError):
        # JSON decoder and match failures must never interpolate the original input.
        raise SystemExit('Missing or invalid production Android client configuration') from None
    with path.open('xb') as file:
        file.write(data)


def analyzer():
    # Hosted runners ship cmdline-tools without necessarily exporting its bin directory.
    for name in ('ANDROID_HOME', 'ANDROID_SDK_ROOT'):
        if root := os.environ.get(name):
            tool = shutil.which('apkanalyzer', path=str(Path(root) / 'cmdline-tools' / 'latest' / 'bin'))
            if tool:
                return tool
    return shutil.which('apkanalyzer') or 'apkanalyzer'


def normalize(directory):
    # Flutter lowercases the combined flavor. Do not fall back to a plain APK.
    candidates = [p for p in directory.glob('*.apk')
                  if re.fullmatch('app-github-?fcm-release[.]apk', p.name, re.IGNORECASE)]
    target = directory / 'app-github-release.apk'
    if len(candidates) != 1 or target.exists():
        raise SystemExit('Expected one unsigned githubFcm APK and no default APK')
    apk, = candidates
    manifest = subprocess.check_output([analyzer(), 'manifest', 'print', str(apk)])
    service = "./application/service[@{http://schemas.android.com/apk/res/android}name='" + PACKAGE + ".push.UnumMessagingService']"
    if ET.fromstring(manifest).find(service) is None:
        raise SystemExit('FCM service missing in release APK')
    apk.rename(target)


if __name__ == '__main__':
    if sys.argv[1:] == ['normalize']:
        normalize(OUTPUT)
    elif not sys.argv[1:]:
        prepare(os.environ.pop('UNUM_FIREBASE_ANDROID_CLIENT_JSON', ''), RESOURCE)
    else:
        raise SystemExit('Expected no arguments or normalize')
