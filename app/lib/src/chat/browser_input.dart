import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

typedef BrowserSend = void Function(String type, [Map<String, Object> fields]);

/// Turns the device's keyboard and IME into input for the remote field. The
/// local buffer only exists so keyboards have something to edit: invisible
/// padding makes Backspace detectable when nothing was typed yet.
class BrowserTextInput with TextInputClient {
  BrowserTextInput(this.send, {required this.onClosed});
  final BrowserSend send;
  final VoidCallback onClosed;

  static final _pad = '\u200b' * 8;
  static final _empty = TextEditingValue(
    text: _pad,
    selection: TextSelection.collapsed(offset: _pad.length),
  );

  TextInputConnection? _connection;
  TextEditingValue _value = _empty;
  String _committed = '', _composing = '';
  (bool, bool)? _kind;

  bool get attached => _connection?.attached ?? false;
  bool get composing => _composing.isNotEmpty;

  /// Returns whether this made a new connection.
  bool open(int viewId, {required bool multiline, required bool private}) {
    if (attached && _kind == (multiline, private)) {
      _connection!.show();
      return false;
    }
    _connection?.close();
    _kind = (multiline, private);
    _clear();
    _connection = TextInput.attach(
      this,
      TextInputConfiguration(
        viewId: viewId,
        inputType: multiline ? TextInputType.multiline : TextInputType.text,
        inputAction: multiline ? TextInputAction.newline : TextInputAction.go,
        obscureText: private,
        autocorrect: false,
        enableSuggestions: !private,
        enableIMEPersonalizedLearning: false,
      ),
    );
    _connection!
      ..setEditingState(_value)
      ..show();
    return true;
  }

  /// Places the platform's text element and IME candidates over the page.
  void place(Size size, Matrix4 transform, Rect caret) {
    if (!attached) return;
    _connection!
      ..setEditableSizeAndTransform(size, transform)
      ..setCaretRect(caret)
      ..setComposingRect(caret);
  }

  void close() {
    _connection?.close();
    _connection = null;
    _clear();
  }

  /// The remote caret moved, so earlier text can no longer be edited here.
  void reset() {
    if (_value == _empty) return;
    if (composing) send('text', {'text': _composing});
    _clear();
    if (attached) _connection!.setEditingState(_value);
  }

  void _clear() {
    _value = _empty;
    _committed = _composing = '';
  }

  void _insert(String text) {
    final lines = text.replaceAll('\r', '').split('\n');
    for (final (i, line) in lines.indexed) {
      if (i > 0) send('key', {'key': 'Enter', 'modifiers': 0});
      for (var at = 0; at < line.length;) {
        var end = (at + 2000).clamp(0, line.length);
        // Never cut an emoji in half.
        if (end < line.length && (line.codeUnitAt(end) & 0xfc00) == 0xdc00) end--;
        send('text', {'text': line.substring(at, end)});
        at = end;
      }
    }
  }

  void paste(String text) {
    reset();
    _insert(text);
  }

  @override
  void updateEditingValue(TextEditingValue value) {
    _value = value;
    final lost = _pad.length - '\u200b'.allMatches(value.text).length;
    String visible(String s) => s.replaceAll('\u200b', '');
    final range = value.composing;
    final active = range.isValid && !range.isCollapsed;
    final composed = active ? visible(range.textInside(value.text)) : '';
    final committed = active
        ? visible(range.textBefore(value.text) + range.textAfter(value.text))
        : visible(value.text);

    var same = 0;
    while (same < _committed.length &&
        same < committed.length &&
        _committed.codeUnitAt(same) == committed.codeUnitAt(same)) {
      same++;
    }
    final erased = _committed.substring(same).characters.length + (lost > 0 ? lost : 0);
    final added = committed.substring(same);
    if (composing && (erased > 0 || (added.isEmpty && composed.isEmpty))) {
      send('compose', {'text': ''});
      _composing = '';
    }
    for (var i = 0; i < erased; i++) {
      send('key', {'key': 'Backspace', 'modifiers': 0});
    }
    if (added.isNotEmpty) {
      _insert(added);
      _composing = '';
    }
    if (composed != _composing) send('compose', {'text': composed});
    _committed = committed;
    _composing = composed;
    // Restore the padding, and keep a long session from growing the buffer.
    if (!active && (lost > 0 || committed.length > 500 || committed.contains('\n'))) {
      _clear();
      _connection?.setEditingState(_value);
    }
  }

  @override
  void performAction(TextInputAction action) {
    // A newline action also arrives as text in multiline fields.
    if (action == TextInputAction.newline) return;
    reset();
    send('key', {'key': 'Enter', 'modifiers': 0});
  }

  @override
  void connectionClosed() {
    _connection?.connectionClosedReceived();
    _connection = null;
    _clear();
    onClosed();
  }

  @override
  TextEditingValue? get currentTextEditingValue => _value;
  @override
  AutofillScope? get currentAutofillScope => null;
  @override
  void performPrivateCommand(String action, Map<String, dynamic> data) {}
  @override
  void showAutocorrectionPromptRect(int start, int end) {}
  @override
  void updateFloatingCursor(RawFloatingCursorPoint point) {}
}
