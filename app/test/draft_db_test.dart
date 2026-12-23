import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unum_app/src/chat/draft_db.dart';
import 'package:unum_app/src/chat/drafts.dart';
import 'package:unum_app/src/core_client.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.directory);
  final Directory directory;

  @override
  Future<String> getApplicationSupportPath() async => directory.path;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late String namespace;
  late int now;
  DraftDb open([String suffix = '']) {
    final db = DraftDb('$namespace$suffix');
    addTearDown(db.close);
    return db;
  }

  setUp(() async {
    if (!kIsWeb) {
      final original = PathProviderPlatform.instance;
      final dir = await Directory.systemTemp.createTemp('draft-test-');
      PathProviderPlatform.instance = _Paths(dir);
      addTearDown(() async {
        PathProviderPlatform.instance = original;
        await dir.delete(recursive: true);
      });
    }
    now = DateTime.now().microsecondsSinceEpoch - 1000000;
    namespace = 'test-$now';
  });

  test('encrypted drafts survive reopen, isolate logins and clear on logout', () async {
    Future<ChatDraftStore> session(String token) async {
      final store = ChatDraftStore(CoreApi(const CoreConfig(baseUrl: 'https://test.invalid')), login: token);
      addTearDown(store.close);
      await store.load();
      return store;
    }

    final a = await session(namespace);
    const edit = TextEditingValue(text: '한글🙂', selection: TextSelection(baseOffset: 2, extentOffset: 0));
    const panel = {'selected': 'sample', 'conversation': 'original', 'ratio': 0.47, 'expanded': false};
    const second = {'selected': 'agent', 'conversation': 'second', 'ratio': 0.6, 'expanded': true};
    a.savePanel('original', panel);
    a.savePanel('second', second);
    a.savePanel('chat', {'selected': 'deleted'});
    a.saveSearches(['한글', 'build']);
    a.get(null, null).edit(edit);
    a.get('chat', null).submit('pending');
    await a.close();
    a.savePanel('original', panel);
    a.saveSearches(['late']);
    expect(a.panel('original'), isNull);
    expect(a.recentSearches, isEmpty);
    final b = await session('other-$namespace');
    expect(b.panel('original'), isNull);
    expect(b.recentSearches, isEmpty);
    expect(b.get(null, null).empty, isTrue);
    final restored = await session(namespace);
    // A late creation callback must not re-home an old login's draft.
    b.created(restored.get(null, null), 'new');
    expect(b.get('new', null).empty, isTrue);
    expect(restored.panel('original'), panel);
    restored.savePanel('original', null);
    expect(restored.recentSearches, ['한글', 'build']);
    expect(restored.get(null, null).value, edit);
    expect(restored.get('chat', null).value.text, 'pending');
    restored.delete('chat', null);
    await restored.close();
    final reopened = await session(namespace);
    expect(reopened.panel('original'), isNull);
    expect(reopened.panel('second'), second);
    expect(reopened.panel('chat'), isNull);
    expect(reopened.get('chat', null).empty, isTrue);
    expect(reopened.get(null, null).value, edit);
    await reopened.close(clear: true);
    final signedOut = await session(namespace);
    expect(signedOut.get(null, null).empty, isTrue);
    expect(signedOut.panel('second'), isNull);
    expect(signedOut.recentSearches, isEmpty);
  });

  test('close drains pending writes and reopening restores opaque JSON', () async {
    final db = open();
    const json = '{"text":"초안🙂"}';
    await Future.wait([db.write('', json, now), db.close()]);
    expect(await open().load(), {'': json});
  });

  test('independent connections compare versions atomically, including deletion', () async {
    final a = open();
    final b = open();
    await Future.wait([a.write('k', 'new', now + 1), b.write('k', 'old', now)]);
    await b.write('k', 'equal', now + 1);
    expect(await b.load(), {'k': 'new'});
    await a.write('k', null, now + 3);
    await b.write('k', 'stale', now + 2);
    expect(await open().load(), isEmpty);
    await b.write('k', 'again', now + 4);
    expect(await a.load(), {'k': 'again'});
  });

  test('clear isolates namespaces and rejects delayed writes even to unseen keys', () async {
    final a = open();
    final other = open(':other');
    await a.write('k', 'a', now);
    await other.write('k', 'b', now);
    await a.clear();
    await open().write('late', 'stale', now);
    expect(await a.load(), isEmpty);
    expect(await other.load(), {'k': 'b'});
  });

  test('rejects drafts 30 days old while retaining recent drafts', () async {
    final db = open();
    await db.write('expired', 'old', now - const Duration(days: 30).inMicroseconds);
    await db.write('recent', 'new', now - const Duration(days: 29).inMicroseconds);
    expect(await db.load(), {'recent': 'new'});
  });
}
