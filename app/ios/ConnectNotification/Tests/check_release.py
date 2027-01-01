"""Check unsigned bundle metadata and the exact re-signing entitlement inputs."""
import plistlib
import sys
from pathlib import Path


def read(path):
    with path.open('rb') as stream:
        return plistlib.load(stream)


def require(ok, message):
    if not ok:
        raise SystemExit(message)


root = Path(__file__).resolve().parents[2]
app = Path(sys.argv[1])
condition = sys.argv[2]
require(condition in ('', 'UNUM_APNS'), 'Unexpected compilation condition')
base = 'net.tinyrack.unum'
prefix = '$(AppIdentifierPrefix)'
for target, bundle in [('Runner', app), ('ConnectNotification', app / 'PlugIns/ConnectNotification.appex')]:
    info = read(bundle / 'Info.plist')
    require(info.get('ConnectPushCondition') == condition, f'{target}: APNs build mismatch')
    require(info.get('ConnectPushKeychainGroup') == base + '.push', f'{target}: unexpected group prefix')
    runner = target == 'Runner'
    require(info.get('ConnectKeychainGroup') == (base if runner else None), f'{target}: login group')
    for production in (False, True):
        path = root / target / ('Production.entitlements' if production else target + '.entitlements')
        groups = [prefix + (base if runner else base + '.ConnectNotification')]
        expected = {'keychain-access-groups': groups}
        if production:
            groups.append(prefix + base + '.push')
            if runner:
                expected['aps-environment'] = 'production'
        require(read(path) == expected, f'{path}: wrong capabilities or unsafe keychain sharing')
print('Validated private login group and notification-only sharing:', condition or 'APNs disabled')
