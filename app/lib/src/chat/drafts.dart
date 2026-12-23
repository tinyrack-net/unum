import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/widgets.dart';
import 'package:pinenacl/x25519.dart' as nacl;

import '../core_client.dart';
import 'attachments.dart';
import 'draft_db.dart';

/// Session-scoped: the login survives restarts, but neither the token nor
/// plaintext messages are copied to the draft database.
class ChatDraftStore {
  ChatDraftStore(this.api, {String? login}) {
    if (login == null) return; // Demo / memory only.
    final seed = utf8.encode(jsonEncode([api.config.baseUrl, login]));
    _db = DraftDb(Hmac(sha256, seed).convert(utf8.encode('draft namespace')).toString());
    _box = nacl.SecretBox(
      nacl.Uint8List.fromList(Hmac(sha256, seed).convert(utf8.encode('draft content')).bytes),
    );
    _lifecycle = AppLifecycleListener(
      onStateChange: (state) {
        if (state != AppLifecycleState.resumed) flush();
      },
    );
  }
  final CoreApi api;
  DraftDb? _db;
  late final nacl.SecretBox _box;
  AppLifecycleListener? _lifecycle;
  final _saved = <String, String>{};
  final _live = <String, ChatDraft>{};
  bool _closed = false;
  int _version = 0;
  int get _next {
    final now = DateTime.now().microsecondsSinceEpoch;
    return _version = now > _version ? now : _version + 1;
  }

  // Reuse the encrypted, login-scoped local store; never send query history
  // to the server or leave it in plaintext preferences.
  static const _historyKey = 'search:recent';
  List<String> _history = const [];
  List<String> get recentSearches => _history;
  void saveSearches(Iterable<String> values) {
    if (_closed) return;
    _history = List.unmodifiable(values.take(5));
    _write(_historyKey, _history.isEmpty ? null : {'key': _historyKey, 'values': _history}, _next);
  }

  // Keep panel references separate from draft text: sending clears the
  // composer but should not close the conversation's desktop panel.
  final _panels = <String, Map<String, dynamic>>{};
  String _panelKey(String id) => 'desktop:panel:$id';

  Map<String, dynamic>? _readPanel(String key) {
    final raw = _saved.remove(key);
    if (raw == null) return null;
    try {
      final bytes = _box.decrypt(nacl.EncryptedMessage.fromList(base64Decode(raw)));
      final data = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
      if (data.remove('key') == key) return data;
    } catch (_) {
      // Ignore a corrupt row without affecting other conversations.
    }
    return null;
  }

  Map<String, dynamic>? panel(String id) {
    final cached = _panels[id];
    if (cached != null) return cached;
    final data = _readPanel(_panelKey(id));
    if (data == null || (data['conversation'] != null && data['conversation'] != id)) return null;
    return _panels[id] = data;
  }

  void savePanel(String id, Map<String, dynamic>? value) {
    if (_closed) return;
    final key = _panelKey(id);
    _saved.remove(key);
    if (value == null) {
      _panels.remove(id);
    } else {
      _panels[id] = value;
    }
    _write(key, _panels[id], _next);
  }

  Future<void> load() async {
    try {
      final rows = await _db?.load();
      if (!_closed && rows != null) {
        _saved.addAll(rows);
        // Older clients saved a single panel. Only its origin may inherit it.
        const legacyKey = 'desktop:panel';
        if (_saved.containsKey(legacyKey)) {
          final legacy = _readPanel(legacyKey);
          final id = legacy?['conversation'];
          if (id is String && id.isNotEmpty && !_saved.containsKey(_panelKey(id))) {
            savePanel(id, legacy);
          }
          _write(legacyKey, null, _next);
        }
        final raw = _saved.remove(_historyKey);
        if (raw != null) {
          final data =
              jsonDecode(utf8.decode(_box.decrypt(nacl.EncryptedMessage.fromList(base64Decode(raw))))) as Map;
          if (data['key'] == _historyKey) _history = List<String>.unmodifiable(data['values'] as List);
        }
      }
    } catch (_) {
      /* Private browsing or unavailable storage: keep working in memory. */
    }
  }

  static String _key(String? id, String? project) => id != null
      ? 'chat:$id'
      : project == null
      ? 'global'
      : 'project:$project';
  ChatDraft get(String? id, String? project) {
    final key = _key(id, project);
    return _live.putIfAbsent(key, () {
      final draft = ChatDraft._(this, key);
      final raw = _saved.remove(key);
      if (raw != null) {
        try {
          final decoded = _box.decrypt(nacl.EncryptedMessage.fromList(base64Decode(raw)));
          final data = jsonDecode(utf8.decode(decoded)) as Map;
          if (data['key'] == key) draft._restore(data);
        } catch (_) {
          /* Ignore a corrupt or unauthenticated row in isolation. */
        }
      }
      return draft;
    });
  }

  bool moveNew(String? from, String? to) {
    if (from == to) return true;
    final source = get(null, from);
    if (source.empty) return true;
    final target = get(null, to);
    if (!target.empty) return false;
    target._detach();
    _move(source, target._key);
    return true;
  }

  void created(ChatDraft source, String id) => _move(source, _key(id, null));
  void _move(ChatDraft source, String key) {
    if (_closed || source._store != this || source._removed || source._key == key) return;
    final old = source._key;
    _live.remove(old);
    _live[key] = source.._key = key;
    source._changed();
    source.flush();
    _write(old, null, _next);
  }

  void delete(String? id, String? project) {
    if (id != null) savePanel(id, null);
    final key = _key(id, project);
    _saved.remove(key);
    final draft = _live.remove(key);
    draft?.files.clear();
    draft?._detach();
    _write(key, null, _next);
  }

  void _write(String key, Map<String, dynamic>? data, int version) {
    if (_db == null || _closed) return;
    final encoded = data == null
        ? null
        : base64Encode(_box.encrypt(utf8.encode(jsonEncode({'key': key, ...data}))).toList());
    unawaited(_db!.write(key, encoded, version).catchError((Object _) {}));
  }

  void flush() {
    for (final draft in _live.values) {
      draft.flush();
    }
  }

  Future<void> close({bool clear = false}) async {
    if (_closed) return;
    if (!clear) flush();
    _closed = true;
    _lifecycle?.dispose();
    for (final draft in _live.values) {
      draft._detach();
    }
    _live.clear();
    _panels.clear();
    _saved.clear();
    _history = const [];
    try {
      if (clear) await _db?.clear(through: _next);
    } catch (_) {
      /* Storage errors must not block sign-out. */
    }
    await _db?.close();
  }
}

class ChatDraft {
  ChatDraft._(this._store, this._key) : files = DraftAttachments(_store.api) {
    files.addListener(_changed);
  }
  final ChatDraftStore _store;
  String _key;
  final DraftAttachments files;
  TextEditingValue _value = TextEditingValue.empty;
  TextEditingValue get value => _value;
  bool get empty => _pending == null && _value.text.isEmpty && !files.hasFiles;
  Timer? _timer;
  int _version = 0;
  bool _removed = false;
  // Keep the submitted snapshot durable until the server starts the turn.
  // The editor is already empty when the composer invokes onSend.
  ({String text, List<ChatAttachment> files, List<Map<String, dynamic>> refs})? _pending;

  void _restore(Map data) {
    final text = data['text'] as String;
    _value = TextEditingValue(
      text: text,
      selection: TextSelection(
        baseOffset: (data['base'] as int).clamp(0, text.length),
        extentOffset: (data['extent'] as int).clamp(0, text.length),
      ),
    );
    files.restore(data['files'] as List);
  }

  void edit(TextEditingValue input) {
    final next = input.copyWith(
      composing: TextRange.empty,
      selection: input.selection.isValid
          ? input.selection
          : TextSelection.collapsed(offset: input.text.length),
    );
    if (next == _value) return;
    final wasEmpty = empty;
    _value = next;
    if (!wasEmpty || !empty) _changed();
  }

  void _changed() {
    if (_removed || _store._db == null) return;
    _version = _store._next;
    _timer?.cancel();
    _timer = Timer(const Duration(milliseconds: 350), flush);
  }

  void flush() {
    if (_timer == null || _removed) return;
    _timer!.cancel();
    _timer = null;
    final pending = _pending;
    final refs = [...?pending?.refs, ...files.toJson()];
    final value = pending == null ? _value : _recover(pending.text);
    _store._write(
      _key,
      value.text.isEmpty && refs.isEmpty
          ? null
          : {
              'text': value.text,
              'base': value.selection.baseOffset,
              'extent': value.selection.extentOffset,
              'files': refs,
            },
      _version,
    );
  }

  TextEditingValue _recover(String text) {
    if (text.isEmpty) return _value;
    final prefix = _value.text.isEmpty ? text : '$text\n';
    final selection = _value.selection;
    return TextEditingValue(
      text: prefix + _value.text,
      selection: TextSelection(
        baseOffset: prefix.length + (selection.isValid ? selection.baseOffset : 0),
        extentOffset: prefix.length + (selection.isValid ? selection.extentOffset : 0),
      ),
    );
  }

  List<ChatAttachment> submit(String text, {bool includeFiles = true}) {
    final refs = includeFiles ? files.toJson() : const <Map<String, dynamic>>[];
    final result = includeFiles ? files.take() : const <ChatAttachment>[];
    _pending = (text: text, files: result, refs: refs);
    _changed();
    flush();
    return result;
  }

  void finish({required bool accepted}) {
    final pending = _pending;
    if (_removed || pending == null) return;
    _pending = null;
    if (!accepted) {
      _value = _recover(pending.text);
      files.putBack(pending.files);
    }
    _changed();
    flush();
  }

  void _detach() {
    _removed = true;
    _timer?.cancel();
    files.detach();
  }
}
