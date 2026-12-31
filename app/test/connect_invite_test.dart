import 'dart:convert';
import 'dart:math';

import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/src/connect/invite.dart';
import 'package:uuid/uuid.dart';

const _prefix = 'unum://connect/v1#';
String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
String _wrap(String json) => '$_prefix${_encode(utf8.encode(json))}';
String _token(int length) {
  final random = Random.secure();
  return _encode(List.generate(length, (_) => random.nextInt(256)));
}

void main() {
  final now = DateTime.now().toUtc();
  final expires = now.millisecondsSinceEpoch ~/ 1000 + 60;
  final deadline = DateTime.fromMillisecondsSinceEpoch(expires * 1000, isUtc: true);
  final secret = _token(32);
  final fields = <String, Object?>{
    'v': 1,
    'server_id': const Uuid().v4(),
    'invite_id': const Uuid().v4(),
    'secret': secret,
    'fingerprint': _token(32),
    'expires_at': expires,
    'direct_url': 'https://server.example:8443',
    'relay_url': 'https://relay.example',
    'remote': true,
    'push': false,
  };
  final json = jsonEncode(fields);
  final link = _wrap(json);
  ConnectInvite parse(String input) => ConnectInvite.parse(input, now: now);

  void rejects(void Function() action) {
    try {
      action();
    } on FormatException catch (error) {
      expect(
        error.source == null &&
            !error.toString().contains(secret) &&
            !error.toString().contains(link.substring(_prefix.length)),
        true,
      );
      return;
    }
    throw StateError('Invalid invitation accepted');
  }

  void invalid(Map<String, Object?> changed) => rejects(() => parse(_wrap(jsonEncode(changed))));

  test('only current trusted remote-only named invitations can request on scan', () {
    final data = {...fields, 'server_name': '우리 집 Unum', 'relay_url': 'https://connect.unum.tinyrack.net'}
      ..remove('direct_url');
    final invite = ConnectInvite.fromJson(data, now: now);
    expect(invite.canAutoRequest, isTrue);
    expect(parse(invite.toLink()).serverName, '우리 집 Unum');
    expect(() => ConnectInvite.fromJson(data, now: deadline), throwsA(isA<ConnectInviteExpired>()));
    for (final changed in [
      {...data, 'push': true},
      {...data, 'direct_url': 'https://home.invalid'},
      {...data, 'relay_url': 'https://other.invalid'},
      {...data, 'expires_at': expires + 500},
      {...data}..remove('server_name'),
    ]) {
      expect(ConnectInvite.fromJson(changed).canAutoRequest, isFalse);
    }
    for (final bad in [null, '', ' ', 'bad\nname', 'a\u202eb', 'x' * 65, false]) {
      invalid({...data, 'server_name': bad});
    }
  });
  test('approval requires a canonical full device fingerprint', () {
    expect(ConnectInvite.validDeviceFingerprint(_token(32)), isTrue);
    expect(ConnectInvite.validDeviceFingerprint('short'), isFalse);
    expect(ConnectInvite.validDeviceFingerprint(_token(31)), isFalse);
  });
  test('round trips all fields without exposing QR contents in diagnostics', () {
    final invite = parse(link);
    expect(invite.toLink(now: now) == link, true);
    expect(invite.secret == secret && invite.fingerprint == fields['fingerprint'], true);
    expect(invite.toString() == 'ConnectInvite(<redacted>)', true);
    expect(invite.remote && !invite.push && invite.expiresAt == expires, true);
  });
  test('accepts direct-only and relay-only, normalizes root slash and port', () {
    final local = {...fields, 'remote': false, 'push': true, 'direct_url': 'https://[::1]:443/'}
      ..remove('relay_url');
    final invite = ConnectInvite.fromJson(local, now: now);
    expect(parse(invite.toLink(now: now)).directUrl.toString() == 'https://[::1]', true);
    expect(invite.relayUrl == null, true);
    final relay = {...fields}..remove('direct_url');
    expect(parse(_wrap(jsonEncode(relay))).directUrl == null, true);
    invalid({...local, 'remote': true});
    invalid({...local, 'push': false});
    invalid({...relay, 'remote': false, 'push': true});
    invalid({...local}..remove('direct_url'));
  });
  test('rejects at expiry including re-serialization', () {
    final invite = ConnectInvite.parse(link, now: deadline.subtract(const Duration(milliseconds: 1)));
    rejects(() => ConnectInvite.parse(link, now: deadline));
    rejects(() => invite.toLink(now: deadline));
    invalid({...fields, 'expires_at': expires - 61});
  });
  test('rejects malformed envelope, UTF8, JSON and duplicate keys', () {
    for (final bad in [
      link.replaceFirst('/v1', '/v2'),
      link.replaceFirst('#', '?x#'),
      '$link=',
      '$link#',
      '$_prefix%41',
      '${_prefix}A',
      '$_prefix${_encode([255])}',
      _wrap('[]'),
      _wrap('$json!'),
      _wrap('{"v":2,${json.substring(1)}'),
      _wrap('{"secr\\u0065t":"",${json.substring(1)}'),
    ]) {
      rejects(() => parse(bad));
    }
  });
  test('requires exact v1 field types and UUID version and variant', () {
    for (final key in fields.keys) {
      invalid({...fields, key: null});
      if (key != 'direct_url') invalid({...fields}..remove(key));
    }
    final id = fields['server_id'] as String;
    for (final change in [
      {'v': 2},
      {'v': '1'},
      {'push': 1},
      {'remote': 'true'},
      {'extra': true},
      {'expires_at': '$expires'},
      {'server_id': id.replaceRange(14, 15, '5')},
      {'invite_id': id.replaceRange(19, 20, '7')},
      {'server_id': id.replaceRange(0, 1, 'A')},
    ]) {
      invalid({...fields, ...change});
    }
  });
  test('requires canonical unpadded 32-byte values', () {
    for (final key in ['secret', 'fingerprint']) {
      for (final value in [
        _token(31),
        _token(33),
        '$secret=',
        secret.replaceRange(42, 43, 'B'),
        secret.replaceRange(0, 1, '+'),
      ]) {
        invalid({...fields, key: value});
      }
    }
  });
  test('rejects non-origin and ambiguous authorities on either route', () {
    for (final key in ['direct_url', 'relay_url']) {
      for (final value in [
        'http://host',
        'https://',
        'https://@host',
        'https://$secret@host',
        'https://host?',
        'https://host#',
        'https://host/path',
        'https://host/..',
        'https://host%2f',
        'https://host\\',
        'https://host:0',
        'https://host:65536',
        'https://[bad]',
        'https://127.1',
        'https://a..b',
      ]) {
        invalid({...fields, key: value});
      }
    }
  });
}
