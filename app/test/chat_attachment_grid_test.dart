import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/gestures.dart' show PointerDeviceKind, kSecondaryMouseButton;
import 'package:flutter/services.dart' show LogicalKeyboardKey, MethodChannel;
import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/chat/attachments.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/files/viewer.dart';
import 'package:unum_app/src/files/viewer_controls.dart';
import 'package:unum_app/src/files/thumbnail.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';

const first = ChatAttachment('a', 'one.txt', 'text/plain', 1, null, null);
const second = ChatAttachment('b', 'two.txt', 'text/plain', 1, null, null);
const expired = ChatAttachment('c', 'expired.txt', 'text/plain', 1, null, null, 'expired');
const removed = ChatAttachment('d', 'removed.txt', 'text/plain', 1, null, null, 'deleted');

class _Api extends CoreApi {
  _Api() : super(const CoreConfig(baseUrl: 'http://localhost'));
  final galleries = <Completer<List<ChatAttachment>>>[];
  int requests = 0;
  @override
  Future<GalleryPage> conversationFiles(String id, {String? around, String? cursor, int? limit}) async {
    requests++;
    final items = galleries.isEmpty ? const [first, second] : await galleries.removeAt(0).future;
    return GalleryPage(items, 0, items.length);
  }

  final reads = <String>[];
  final discarded = <String>[];

  @override
  Future<Uint8List?> attachmentThumbnail(String id) async => id == 'image'
      ? base64Decode(
          'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII=',
        )
      : null;

  @override
  Future<List<int>> attachmentBytes(String id) async {
    reads.add(id);
    return utf8.encode(id);
  }

  @override
  Future<void> discardAttachment(String id) async => discarded.add(id);
}

class _Session extends AppSession {
  _Session() : super.demo();
  @override
  final _Api api = _Api();
}

Widget _app(Widget child) => MaterialApp(
  localizationsDelegates: appDelegates,
  theme: TinyrackTheme.light(),
  home: Scaffold(body: child),
);

class _ImageApi extends _Api {
  int thumbnails = 0;
  bool missing = false;
  @override
  Future<Uint8List?> attachmentThumbnail(String id) {
    thumbnails++;
    if (missing) return Future.value();
    return super.attachmentThumbnail(id);
  }
}

class _ImageSession extends AppSession {
  _ImageSession() : super.demo();
  @override
  final _ImageApi api = _ImageApi();
}

void main() {
  const imageFile = ChatAttachment('image', 'sample.png', 'image/png', 123, 32, 32);

  testWidgets('gallery and independent grids share only successful frames for one client', (t) async {
    final a = _ImageApi(), b = _ImageApi();
    addTearDown(() => evictAttachmentThumbnails(a));
    addTearDown(() => evictAttachmentThumbnails(b));
    Future<void> read(_ImageApi api, {bool available = true}) async {
      final frame = await galleryThumbnail(FileSource.attachment(api, imageFile));
      expect(frame != null, available);
      frame?.dispose();
    }

    await t.runAsync(() async {
      a.missing = true;
      await read(a, available: false);
      a.missing = false;
      await Future.wait([read(a), read(a)]);
      await read(b);
    });
    expect(a.thumbnails, 2);
    expect(b.thumbnails, 1);
    await t.pumpWidget(_app(AttachmentGrid(a, const [imageFile])));
    expect(find.descendant(of: find.byType(FileThumbnail), matching: find.byType(RawImage)), findsOneWidget);
    expect(a.thumbnails, 2);
    await t.pumpWidget(const SizedBox());
    evictAttachmentThumbnails(a, imageFile.id);
    await t.runAsync(() async {
      await read(a);
      evictAttachmentThumbnails(a);
      await read(a, available: false);
      await read(b);
    });
    expect(a.thumbnails, 3);
    expect(b.thumbnails, 1);
    expect(a.reads, isEmpty);
  });

  testWidgets('scrolling back paints the previous thumbnail immediately without another request', (t) async {
    final session = _ImageSession();
    addTearDown(session.dispose);
    await t.pumpWidget(
      _app(
        ReadOnlyTranscript(
          session: session,
          items: [
            const AssistantItem('Image preview'),
            const AssistantAttachmentItem(imageFile),
            for (var i = 0; i < 80; i++) AssistantItem('Message $i'),
          ],
        ),
      ),
    );
    final image = find.descendant(of: find.byType(FileThumbnail), matching: find.byType(RawImage));
    for (var i = 0; i < 100 && image.evaluate().isEmpty; i++) {
      await t.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
      await t.pump();
    }
    expect(image, findsOneWidget);
    final scroll = t.state<ScrollableState>(find.byType(Scrollable).first).position;
    scroll.jumpTo(scroll.maxScrollExtent);
    await t.pumpAndSettle();
    expect(find.byType(FileThumbnail), findsNothing);
    scroll.jumpTo(0);
    await t.pump();
    expect(session.api.thumbnails, 1);
    expect(image, findsOneWidget);
  });

  testWidgets('grouped HTML cards opt into static previews independently', (t) async {
    const channel = MethodChannel('net.tinyrack.unum/capsule-capture');
    t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (_) async => false);
    addTearDown(() => t.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(
      _app(
        ReadOnlyTranscript(
          session: session,
          items: const [
            AssistantAttachmentItem(ChatAttachment('x', 'a.htm', 'text/html', 1, null, null)),
            AssistantAttachmentItem(first),
            AssistantAttachmentItem(ChatAttachment('y', 'b.HTML', 'text/html', 1, null, null)),
          ],
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(t.widgetList<FileThumbnail>(find.byType(FileThumbnail)).map((tile) => tile.renderHtml), [
      true,
      false,
      true,
    ]);
  });

  testWidgets('local files survive failure; a late index preserves selection and is reused', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    final api = session.api;
    final failed = Completer<List<ChatAttachment>>(), complete = Completer<List<ChatAttachment>>();
    api.galleries.addAll([failed, complete]);
    const earlier = ChatAttachment('e', 'earlier.txt', 'text/plain', 1, null, null);
    await t.binding.setSurfaceSize(const Size(1280, 800));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      _app(
        FileWorkspace(
          child: ConversationGallery(
            session: session,
            conversation: 'chat',
            attachments: () => const [first, expired, second, first, removed],
            child: AttachmentGrid(api, const [second]),
          ),
        ),
      ),
    );
    Future<void> open() async {
      await t.tapAt(t.getCenter(find.byType(FileThumbnail).first));
      await t.pumpAndSettle();
    }

    await open();
    expect(find.text('2 / 2'), findsOneWidget);
    failed.completeError(const ApiException(503, 'offline'));
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await t.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    await t.pump(const Duration(seconds: 2));
    final beforeRefresh = api.reads.toList();
    expect(beforeRefresh.last, first.id);
    complete.complete(const [earlier, first, second]);
    await t.pumpAndSettle();
    expect(find.text('2 / 3'), findsOneWidget);
    expect(api.reads, beforeRefresh);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await t.pumpAndSettle();
    await open();
    expect(find.text('3 / 3'), findsOneWidget);
    expect(api.requests, 2);
    session.activity.resources.changes.value = {'files', 'gallery:other'};
    await t.pump(const Duration(milliseconds: 200));
    expect(api.requests, 2);
    session.activity.resources.changes.value = {'files', 'gallery:chat'};
    await t.pump(const Duration(milliseconds: 200));
    await t.pumpAndSettle();
    expect(find.text('2 / 2'), findsOneWidget);
    expect(api.requests, 3);
    await t.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('user files and adjacent assistant files form separate grids across text', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.binding.setSurfaceSize(const Size(900, 1300));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      _app(
        ReadOnlyTranscript(
          session: session,
          items: const [
            UserItem('question', attachments: [first, second]),
            AssistantAttachmentItem(second),
            AssistantAttachmentItem(first),
            AssistantItem('break'),
            AssistantAttachmentItem(second),
          ],
        ),
      ),
    );
    await t.pumpAndSettle();
    final grids = t.widgetList<AttachmentGrid>(find.byType(AttachmentGrid)).toList();
    expect(grids.map((g) => g.files), [
      [first, second],
      [second, first],
      [second],
    ]);
    expect(grids.map((g) => g.alignment), [WrapAlignment.end, WrapAlignment.start, WrapAlignment.start]);
    expect(find.text('question'), findsOneWidget);
    expect(
      t.getTopLeft(find.text(first.name).first).dx,
      greaterThan(t.getTopLeft(find.text(second.name).at(1)).dx),
    );
  });

  testWidgets('every file send keeps its own gallery and order', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.binding.setSurfaceSize(const Size(900, 1600));
    addTearDown(() => t.binding.setSurfaceSize(null));
    await t.pumpWidget(
      _app(
        ReadOnlyTranscript(
          session: session,
          items: const [
            ToolItem('a', 'file_send', {}, ok: true, output: 'saved'),
            AssistantAttachmentItem(first),
            ToolItem('b', 'file_send', {}, ok: true, output: 'saved'),
            AssistantAttachmentItem(second),
            ToolItem('c', 'file_send', {}, ok: false, output: 'error'),
            AssistantAttachmentItem(first),
            ToolItem('d', 'env_exec', {}, ok: true, output: 'ok'),
            AssistantAttachmentItem(second),
          ],
        ),
      ),
    );
    await t.pumpAndSettle();
    expect(t.widgetList<AttachmentGrid>(find.byType(AttachmentGrid)).map((grid) => grid.files), [
      [first],
      [second],
      [first],
      [second],
    ]);
  });

  testWidgets('grid wraps, retains sources, and skips unavailable files in preview and download', (t) async {
    final api = _Api();
    Widget grid(double width, List<ChatAttachment> files) =>
        _app(SizedBox(width: width, child: AttachmentGrid(api, files)));
    await t.pumpWidget(grid(272, [first, expired, second]));
    await t.pumpAndSettle();
    final thumbnails = find.byType(FileThumbnail);
    final original = t.widget<FileThumbnail>(thumbnails.first).source;
    expect(t.getTopLeft(find.text(first.name)).dy, t.getTopLeft(find.text(currentMessages.filesExpired)).dy);
    expect(t.getTopLeft(thumbnails.last).dy, greaterThan(t.getBottomLeft(thumbnails.first).dy));
    await t.pumpWidget(grid(720, [first, expired, second, removed]));
    await t.pumpAndSettle();
    expect(t.getTopLeft(thumbnails.last).dy, greaterThan(t.getBottomLeft(thumbnails.first).dy));
    expect(t.widget<FileThumbnail>(thumbnails.first).source, same(original));
    expect(thumbnails, findsNWidgets(2));
    expect(find.byType(TRContextMenu), findsNWidgets(2));
    expect(find.byIcon(LucideIcons.download), findsNothing);
    expect(find.text(currentMessages.filesExpired), findsOneWidget);
    expect(find.text(currentMessages.filesRemoved), findsOneWidget);
    await t.tapAt(t.getCenter(thumbnails.last));
    await t.pumpAndSettle();
    expect(find.text(second.name), findsOneWidget);
    expect(find.text('2 / 2'), findsOneWidget);
    await t.tap(find.byIcon(LucideIcons.chevronLeft));
    await t.pumpAndSettle();
    expect(find.text(first.name), findsOneWidget);
    expect(api.reads, isNot(contains(expired.id)));
    expect(api.reads, isNot(contains(removed.id)));
  });

  for (final width in [272.0, 640.0]) {
    testWidgets('square gallery shows every image and document at $width', (t) async {
      await t.binding.setSurfaceSize(const Size(800, 1600));
      addTearDown(() => t.binding.setSurfaceSize(null));
      final api = _Api();
      const files = [
        ChatAttachment('wide', 'wide.png', 'image/png', 1, 640, 160),
        first,
        ChatAttachment('tall', 'tall.jpg', 'image/jpeg', 1, 100, 500),
        second,
        ChatAttachment('zip', 'docs.zip', 'application/zip', 1, null, null),
        ChatAttachment('pdf', 'notes.pdf', 'application/pdf', 1, null, null),
        ChatAttachment('last', 'last.txt', 'text/plain', 1, null, null),
      ];
      for (final count in [1, 2, 4, 7]) {
        await t.pumpWidget(
          _app(SizedBox(width: width, child: AttachmentGrid(api, files.take(count).toList()))),
        );
        await t.pumpAndSettle();
        final cards = find.byType(TRCard);
        expect(cards, findsNWidgets(count));
        final previews = t.widgetList<FileThumbnail>(find.byType(FileThumbnail));
        expect(previews.map((p) => p.source.name), files.take(count).map((f) => f.name));
        expect(previews.map((p) => p.fit), everyElement(BoxFit.cover));
        final columns = count == 1
            ? 1
            : count == 7 && width > 300
            ? 4
            : 2;
        final tile = t.getRect(cards.first);
        for (var i = 0; i < count; i++) {
          final rect = t.getRect(cards.at(i));
          expect(rect.size, Size.square(tile.width));
          expect(rect.right, lessThanOrEqualTo(width));
          expect(rect.left, closeTo(tile.left + (i % columns) * (tile.width + TRSpacing.small), .01));
          expect(rect.top, closeTo(tile.top + (i ~/ columns) * (tile.height + TRSpacing.small), .01));
        }
        for (final file in files.take(count)) {
          expect(find.text(file.name), file.isImage ? findsNothing : findsOneWidget);
        }
      }
    });
  }

  testWidgets('six files balance across two rows instead of leaving a single orphan', (t) async {
    final files = [for (var i = 0; i < 6; i++) ChatAttachment('$i', '$i.txt', 'text/plain', 1, null, null)];
    await t.pumpWidget(_app(SizedBox(width: 580, child: AttachmentGrid(_Api(), files))));
    await t.pumpAndSettle();
    final tiles = find.byType(TRCard);
    expect(t.getRect(tiles.at(2)).top, t.getRect(tiles.first).top);
    expect(t.getRect(tiles.at(3)).top, t.getRect(tiles.last).top);
    expect(t.getRect(tiles.at(3)).top - t.getRect(tiles.first).bottom, TRSpacing.small);
  });

  testWidgets('image trio has no visible labels but supports long press and accessible names', (t) async {
    const photos = [
      ChatAttachment('a', 'cover.png', 'image/png', 1, 160, 96),
      ChatAttachment('b', 'chart.png', 'image/png', 1, 160, 96),
      ChatAttachment('c', 'map.png', 'image/png', 1, 160, 96),
    ];
    await t.pumpWidget(_app(SizedBox(width: 340, child: AttachmentGrid(_Api(), photos))));
    await t.pumpAndSettle();
    final cards = find.byType(TRCard);
    expect(t.getTopLeft(cards.first).dy, t.getTopLeft(cards.last).dy);
    expect(t.getRect(cards.last).right, closeTo(340, .01));
    for (final photo in photos) {
      expect(find.text(photo.name), findsNothing);
      expect(find.bySemanticsLabel(photo.name), findsOneWidget);
    }
    expect(find.text('1 B'), findsNothing);
    await t.longPress(cards.first);
    await t.pumpAndSettle();
    expect(
      find.text(mobileShare ? currentMessages.viewerShare : currentMessages.chatDownload),
      findsOneWidget,
    );
    if (androidDownload) expect(find.text(currentMessages.viewerShare), findsOneWidget);
  });

  testWidgets('same names retain distinct identities across reorder but not a session change', (t) async {
    const other = ChatAttachment('other', 'one.txt', 'text/plain', 1, null, null);
    final api = _Api();
    final thumbnails = find.byType(FileThumbnail);
    await t.pumpWidget(_app(AttachmentGrid(api, const [first, other])));
    final original = t.widget<FileThumbnail>(thumbnails.first).source;
    expect(t.widget<FileThumbnail>(thumbnails.last).source, isNot(same(original)));
    await t.pumpWidget(_app(AttachmentGrid(api, const [other, first])));
    expect(t.widget<FileThumbnail>(thumbnails.last).source, same(original));
    await t.pumpWidget(_app(AttachmentGrid(_Api(), const [other, first])));
    expect(t.widget<FileThumbnail>(thumbnails.last).source, isNot(same(original)));
    await t.sendKeyEvent(LogicalKeyboardKey.tab);
    await t.pumpAndSettle();
    await t.sendKeyEvent(LogicalKeyboardKey.enter);
    await t.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
  });

  testWidgets('secondary click and long press append removable references without reading originals', (
    t,
  ) async {
    await t.binding.setSurfaceSize(const Size(800, 1000));
    addTearDown(() => t.binding.setSurfaceSize(null));
    final api = _Api();
    final draft = DraftAttachments(api);
    addTearDown(draft.dispose);
    await t.pumpWidget(
      _app(
        Column(
          children: [
            AttachmentGrid(api, const [first], alignment: WrapAlignment.end, onAttach: draft.addReference),
            AttachmentGrid(api, const [second], onAttach: draft.addReference),
            ListenableBuilder(
              listenable: draft,
              builder: (context, _) => Row(children: draft.chips(context)),
            ),
          ],
        ),
      ),
    );
    await t.pumpAndSettle();
    api.reads.clear(); // Exclude the original transcript thumbnail previews.
    Future<void> attach() async {
      await t.pumpAndSettle();
      await t.tap(find.text('Attach to message'));
      await t.pumpAndSettle();
    }

    await t.tap(find.byType(TRCard).first, buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
    await attach();
    await t.longPress(find.byType(TRCard).last);
    await attach();
    final chips = find.byType(TRChatAttachment);
    expect(t.widgetList<TRChatAttachment>(chips).map((chip) => chip.name), [first.name, second.name]);
    t.widget<TRChatAttachment>(chips.first).onRemove!();
    await t.pumpAndSettle();
    expect(t.widget<TRChatAttachment>(chips).name, second.name);
    draft.clear();
    expect(api.discarded, isEmpty);
    expect(api.reads, isEmpty);
  });

  for (final width in [390.0, 1280.0]) {
    testWidgets('viewer attaches the selected gallery file at $width', (t) async {
      final session = _Session();
      addTearDown(session.dispose);
      final draft = DraftAttachments(session.api);
      addTearDown(draft.dispose);
      await t.binding.setSurfaceSize(Size(width, 800));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await t.pumpWidget(
        _app(
          FileWorkspace(
            child: ConversationGallery(
              session: session,
              conversation: 'chat',
              attach: (id) => id == 'chat' ? draft.addReference : null,
              attachments: () => const [first],
              child: AttachmentGrid(session.api, const [first], onAttach: draft.addReference),
            ),
          ),
        ),
      );
      await t.pumpAndSettle();
      await t.tapAt(t.getCenter(find.byType(FileThumbnail).first));
      await t.pumpAndSettle();
      await t.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await t.pumpAndSettle();
      final viewer = find.byType(ViewerScaffold);
      if (width < 600) {
        await t.longPress(viewer);
      } else {
        await t.tap(viewer, buttons: kSecondaryMouseButton, kind: PointerDeviceKind.mouse);
      }
      await t.pumpAndSettle();
      await t.tap(find.text('Attach to message'));
      await t.pumpAndSettle();
      final attached = draft.take().single;
      expect(attached.id, second.id);
      expect(attached.isReference, isTrue);
      expect(viewer, width < 600 ? findsNothing : findsOneWidget);
    });
  }

  testWidgets('referenced images use a thumbnail without claiming or reading the original', (t) async {
    final api = _Api();
    final draft = DraftAttachments(api);
    addTearDown(draft.dispose);
    await t.pumpWidget(
      _app(
        ListenableBuilder(
          listenable: draft,
          builder: (context, _) => Row(children: draft.chips(context)),
        ),
      ),
    );
    draft.addReference(const ChatAttachment('image', 'image.png', 'image/png', 123, 32, 32));
    expect(draft.ready, isTrue);
    await t.pumpAndSettle();
    final chip = t.widget<TRChatAttachment>(find.byType(TRChatAttachment));
    expect(chip.image, isA<MemoryImage>());
    expect(api.reads, isEmpty);
    chip.onRemove!();
    await t.pumpAndSettle();
    expect(api.discarded, isEmpty);
    expect(find.byType(TRChatAttachment), findsNothing);
  });

  testWidgets('ready draft chips open as a gallery without consuming the draft', (t) async {
    final api = _Api();
    final draft = DraftAttachments(api)..putBack([first, second]);
    addTearDown(draft.detach);
    await t.pumpWidget(_app(Builder(builder: (context) => Row(children: draft.chips(context)))));
    await t.tap(find.text(first.name));
    await t.pumpAndSettle();
    expect(find.text('1 / 2'), findsOneWidget);
    expect(draft.take(), [first, second]);
    expect(api.discarded, isEmpty);
  });
}
