"""Prepare an extracted unsigned Payload and two entitlement files. Never sign."""
import argparse
import plistlib
import re
from pathlib import Path


def read(path):
    with path.open('rb') as stream:
        return plistlib.load(stream)


def prepare(payload, prefix, team):
    if not all(re.fullmatch('[A-Z0-9]{10}', value) for value in (prefix, team)):
        raise ValueError('Expected App ID prefix and team ID without trailing dots')
    root = Path(__file__).resolve().parents[1]
    app = payload / 'Runner.app'
    base = 'net.tinyrack.unum'
    writes = {}
    for target, bundle in [('Runner', app), ('ConnectNotification', app / 'PlugIns/ConnectNotification.appex')]:
        info_path = bundle / 'Info.plist'
        info = read(info_path)
        runner = target == 'Runner'
        identifier = base if runner else base + '.ConnectNotification'
        output = payload.parent / (target + '.entitlements')
        if (output.exists() or (bundle / 'embedded.mobileprovision').exists()
                or info.get('CFBundleIdentifier') != identifier
                or info.get('ConnectPushCondition') != 'UNUM_APNS'
                or info.get('ConnectPushKeychainGroup') != base + '.push'
                or info.get('ConnectKeychainGroup') != (base if runner else None)):
            raise ValueError('Use a fresh extracted APNs release and empty output directory')
        entitlements = read(root / target / 'Production.entitlements')
        groups = [prefix + '.' + identifier, prefix + '.' + base + '.push']
        if [name.replace('$(AppIdentifierPrefix)', prefix + '.')
                for name in entitlements['keychain-access-groups']] != groups:
            raise ValueError('Unexpected keychain access groups')
        entitlements['keychain-access-groups'] = groups
        entitlements['application-identifier'] = groups[0]
        entitlements['com.apple.developer.team-identifier'] = team
        info['ConnectPushKeychainGroup'] = groups[1]
        if runner:
            info['ConnectKeychainGroup'] = groups[0]
        writes[info_path] = plistlib.dumps(info, fmt=plistlib.FMT_BINARY)
        writes[output] = plistlib.dumps(entitlements)
    for path, contents in writes.items():
        path.write_bytes(contents)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('payload', type=Path)
    parser.add_argument('prefix')
    parser.add_argument('team')
    args = parser.parse_args()
    prepare(args.payload, args.prefix, args.team)
