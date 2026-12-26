import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/attachments.dart';
import 'package:unum_app/src/chat/paste.dart';
import 'package:unum_app/src/chat/paste_native.dart';
import 'package:unum_app/src/core_client.dart';

class _Api extends CoreApi {
  _Api() : super(const CoreConfig(baseUrl: 'http://localhost'));
  final names = <String>[];
  @override
  Future<ChatAttachment> uploadAttachment(String name, List<int> bytes) async {
    names.add(name);
    return ChatAttachment('$name-${names.length}', name, 'image/png', bytes.length, 1, 1);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final png = Uint8List.fromList([137, 80, 78, 71, 13, 10, 26, 10]);
  test('Windows clipboard BMP is transcoded to a real PNG', () async {
    final bmp = Uint8List(58);
    final header = ByteData.sublistView(bmp);
    for (final field in {
      0: 0x4d42,
      2: 58,
      10: 54,
      14: 40,
      18: 1,
      22: 1,
      26: 1,
      28: 24,
      34: 4,
      54: 0xff0000,
    }.entries) {
      header.setUint32(field.key, field.value, Endian.little);
    }
    final file = await imageFile(bmp);
    expect((await file.readAsBytes()).take(8), png);
    expect(file.mimeType, 'image/png');
    expect(file.name, endsWith('.png'));
  });
  late _Api api;
  late DraftAttachments draft;
  late TextEditingController text;
  late FocusNode focus;
  late FutureOr<Uint8List?> image;
  late List<String> paths;
  late int reads;
  setUp(() {
    api = _Api();
    draft = DraftAttachments(api);
    text = TextEditingController(text: 'abc')
      ..selection = const TextSelection(baseOffset: 2, extentOffset: 1);
    focus = FocusNode();
    reads = 0;
    paths = [];
    image = png;
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(const MethodChannel('pasteboard'), (call) async {
      reads++;
      if (call.method == 'files') return paths;
      final data = await image;
      if (!Platform.isWindows || data == null) return data;
      final temp = Directory.systemTemp.createTempSync('unum-paste');
      addTearDown(() => temp.deleteSync());
      return (File('${temp.path}/test.bmp')..writeAsBytesSync(data)).path;
    });
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => switch (call.method) {
        'Clipboard.getData' => {'text': 'x\ny'},
        'Clipboard.hasStrings' => {'value': false},
        _ => null,
      },
    );
  });
  Future<void> show(WidgetTester tester, {bool enabled = true}) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: TinyrackTheme.light(),
        home: Scaffold(
          body: ChatPaste(
            draft: enabled ? draft : null,
            focus: focus,
            controller: text,
            builder: (menu, content) => TRChatComposer(
              focusNode: focus,
              controller: text,
              onSend: (_) {},
              contextMenuBuilder: menu,
              contentInsertionConfiguration: content,
            ),
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pumpAndSettle();
  }

  // Windows pasteboard delivers a temporary file path. Flutter's fake
  // clock cannot advance real file reads/deletes on its own. A loaded host can
  // take seconds, so bound the wait by time rather than by a few short polls.
  Future<void> settleRead(WidgetTester tester, DraftAttachments owner) async {
    await tester.pumpAndSettle();
    final waited = Stopwatch()..start();
    while (!owner.ready && waited.elapsed < const Duration(seconds: 20)) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
    expect(owner.ready, isTrue, reason: 'attachment not read within 20 s');
  }

  Future<void> paste(WidgetTester tester, {bool shift = false, bool apple = false}) async {
    final mod = apple ? LogicalKeyboardKey.metaLeft : LogicalKeyboardKey.controlLeft;
    await tester.sendKeyDownEvent(mod);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(mod);
    await tester.pumpAndSettle();
  }

  testWidgets('paste only attaches image, preserves selection and focus, shift pastes plain text', (
    tester,
  ) async {
    await show(tester);
    final value = text.value;
    final apple = Theme.of(tester.element(find.byType(TRChatComposer))).platform == TargetPlatform.macOS;
    await paste(tester, apple: apple);
    await settleRead(tester, draft);
    expect(api.names.single, startsWith('screenshot-'));
    expect(text.value, value);
    expect(focus.hasPrimaryFocus, isTrue);
    await paste(tester, shift: true, apple: apple);
    expect(api.names, hasLength(1));
    expect(text.text, 'ax\nyc');
    expect(text.selection.extentOffset, 4);
    image = null;
    await paste(tester, apple: apple);
    expect(text.text, 'ax\nyx\nyc');
  }, variant: TargetPlatformVariant.desktop());
  testWidgets('desktop right click paste attaches once', (tester) async {
    await show(tester);
    final click = await tester.startGesture(
      tester.getCenter(find.byType(EditableText)),
      kind: PointerDeviceKind.mouse,
      buttons: 2,
    );
    await click.up();
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste').first);
    await settleRead(tester, draft);
    expect(api.names, hasLength(1));
    expect(text.text, 'abc');
  }, variant: TargetPlatformVariant.desktop());
  testWidgets('image-only long press toolbar includes Paste even without text', (tester) async {
    await show(tester);
    await tester.longPress(find.byType(EditableText));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Paste').first);
    await settleRead(tester, draft);
    expect(api.names, hasLength(1));
    expect(text.text, 'abc');
  }, variant: TargetPlatformVariant.mobile());
  testWidgets('copied file paths win over image and text, preserving order', (tester) async {
    final temp = Directory.systemTemp.createTempSync('paste-files');
    final files = [
      for (final name in ['one.pdf', 'two.txt'])
        File.fromUri(temp.uri.resolve(name))..writeAsStringSync('test'),
    ];
    addTearDown(() {
      for (final file in files) {
        file.deleteSync();
      }
      temp.deleteSync();
    });
    paths = files.map((file) => file.path).toList();
    await show(tester);
    await paste(tester);
    await settleRead(tester, draft);
    expect(api.names, ['one.pdf', 'two.txt']);
    expect(text.text, 'abc');
  });
  testWidgets('disabled clipboard and unfocused composer never read files', (tester) async {
    await show(tester, enabled: false);
    await paste(tester);
    await show(tester);
    focus.unfocus();
    await tester.pump();
    await paste(tester);
    expect(reads, 0);
  });
  testWidgets('keyboard image insertion uses draft, never inserts URI', (tester) async {
    await show(tester);
    final state = tester.state<EditableTextState>(find.byType(EditableText));
    state.insertContent(KeyboardInsertedContent(mimeType: 'image/png', uri: 'content://image', data: png));
    await tester.pumpAndSettle();
    expect(api.names, hasLength(1));
    expect(text.text, 'abc');
  });
  testWidgets('rapid image pastes preserve invocation order, not decoding order', (tester) async {
    final pending = Completer<Uint8List>();
    final first = draft.readPaste(() async => [await imageFile(await pending.future)]);
    final second = draft.readPaste(
      () async => [
        await imageFile(Uint8List.fromList([255, 216, 255, 0])),
      ],
    );
    await tester.pump();
    expect(api.names, isEmpty);
    pending.complete(png);
    await Future.wait([first, second]);
    await tester.pump();
    expect(api.names.map((name) => name.split('.').last), ['png', 'jpeg']);
    expect(draft.ready, isTrue);
  });
  testWidgets('clipboard read blocks submit and cannot follow a draft switch', (tester) async {
    final pending = Completer<Uint8List>();
    image = pending.future;
    await show(tester);
    await paste(tester);
    expect(draft.ready, isFalse);
    final previous = draft;
    draft = DraftAttachments(api);
    await show(tester);
    pending.complete(png);
    await settleRead(tester, previous);
    expect(api.names, isEmpty);
    expect(draft.ready, isTrue);
  });
}
