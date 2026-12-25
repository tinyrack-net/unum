import 'dart:convert';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/files/thumbnail.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/session.dart';

const galleryScenes = {
  'chat.gallery',
  'chat.gallery.top',
  'chat.gallery.mixed',
  'chat.gallery.open',
  'chat.gallery.single',
  'chat.gallery.four',
};

// Distinct raster sizes and horizons expose cropping and letterboxing.
Future<List<int>> _landscape(int i, int w, int h) async {
  final recorder = ui.PictureRecorder();
  final canvas = Canvas(recorder);
  final paint = Paint();
  canvas.drawColor(Color([0xffedab83, 0xff92c7d8, 0xffaba2d5, 0xfff0c882, 0xff79bfaf][i % 5]), BlendMode.src);
  canvas.drawCircle(
    Offset(w * (0.28 + 0.11 * (i % 5)), h * 0.32),
    w.clamp(0, h) * 0.14,
    paint..color = const Color(0xfffff0c1),
  );
  for (var j = 0; j < 3; j++) {
    final y = h * (0.52 + j * 0.16);
    final ridge = Path()
      ..moveTo(0, h.toDouble())
      ..lineTo(0, y)
      ..quadraticBezierTo(w * 0.28, y + (i.isEven ? -1 : 1) * h * 0.32, w * 0.6, y)
      ..lineTo(w.toDouble(), y - h * 0.12)
      ..lineTo(w.toDouble(), h.toDouble())
      ..close();
    canvas.drawPath(ridge, paint..color = Color([0xff658a96, 0xff37616b, 0xff193643][j]));
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(w, h);
  picture.dispose();
  final data = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  return data!.buffer.asUint8List();
}

Iterable<TranscriptItem> _batch(String batch, List<String> titles) sync* {
  for (final (i, title) in titles.indexed) {
    yield SubagentItem(
      SubagentRun.fromJson({
        'id': '$batch-$i',
        'batch': batch,
        'model': 'demo',
        'status': 'completed',
        'steps': 2,
        'started_at': 1750000000,
        'finished_at': 1750000010,
        'activity': [],
        'task': {'agent': 'reviewer', 'title': title, 'task': 'Review $title'},
        'result': 'Checked $title',
      }),
    );
  }
}

Future<Widget> galleryScene(String name) async {
  final session = DemoSession(name, '/c/demo', AppStage.ready);
  final mixed = name == 'chat.gallery.mixed';
  final (count, prompt, reply) = switch (name) {
    'chat.gallery.open' => (5, '표지 시안 다섯 장을 나눠서 검토해 줘.', '모바일과 데스크톱에서 표지 다섯 장을 확인했어요.'),
    'chat.gallery.single' => (1, '세로 표지 한 장만 검토해 줘.', '세로 표지에서 여백과 구도를 확인했어요.'),
    'chat.gallery.four' => (4, '가로와 세로 표지를 두 장씩 보여 줘.', '가로 두 장과 세로 두 장을 골랐어요.'),
    'chat.gallery.mixed' => (12, 'Share all drafts and review notes.', '12 drafts and two review files.'),
    _ => (5, 'Check and share five cover options.', 'All five covers are ready.'),
  };
  final korean = name.endsWith('.open') || name.endsWith('.single') || name.endsWith('.four');
  const sizes = [
    (216, 384),
    (384, 216),
    (240, 320),
    (420, 180),
    (300, 360),
    (320, 320),
    (360, 270),
    (192, 384),
    (360, 216),
    (288, 352),
    (408, 192),
    (240, 300),
  ];
  final items = session.backend.history['demo'] = <TranscriptItem>[
    UserItem(prompt),
    if (name.endsWith('.open'))
      ..._batch('layout', ['모바일 배치 검토', '데스크톱 배치 검토', '명암비와 여백 확인'])
    else if (name.endsWith('.single'))
      ..._batch('portrait', ['세로 표지 구도 검토'])
    else if (!mixed && !korean) ...[
      ..._batch('layout', ['Mobile', 'Desktop', 'Tablet']),
      for (var i = 1; i <= 4; i++)
        ToolItem('inspect-$i', 'file_read', {'id': 'draft-$i'}, ok: true, output: 'OK'),
      ..._batch('review', ['Contrast', 'Framing']),
      for (var i = 1; i <= 3; i++)
        ToolItem('export-$i', 'env_exec', {'cmd': 'render $i'}, ok: true, output: 'Ready'),
      ..._batch('final', ['Portrait', 'Landscape']),
    ],
  ];
  for (final (i, (w, h)) in sizes.take(count).indexed) {
    final id = 'cover-${i + 1}';
    final data = await _landscape(i, w, h);
    session.backend.captureFiles[id] = data;
    items.add(AssistantAttachmentItem(ChatAttachment(id, '$id.png', 'image/png', data.length, w, h)));
    if (mixed && (i == 2 || i == 9)) {
      final note = i == 2;
      final file = note ? 'review.md' : 'sizes.csv';
      final bytes = utf8.encode(
        note ? '# Review\n\nCheck framing and contrast.' : 'Name,Width,Height\nCover,216,384',
      );
      session.backend.captureFiles[file] = bytes;
      items.add(
        AssistantAttachmentItem(
          ChatAttachment(file, file, note ? 'text/markdown' : 'text/csv', bytes.length, null, null),
        ),
      );
    }
  }
  items.add(AssistantItem(reply));
  return LocaleScope(
    notifier: LocaleController.preview(Locale(korean ? 'ko' : 'en')),
    child: UnumApp(session: session),
  );
}

Future<void> settleGallery(WidgetTester tester, String name) async {
  final tiles = find.byType(FileThumbnail);
  if (name.endsWith('.open')) {
    final disclosure = find.byKey(const ValueKey('agent-history-layout'));
    await tester.ensureVisible(disclosure);
    await tester.pumpAndSettle();
    await tester.tap(disclosure);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('layout-0')), findsOneWidget);
  }
  if (name.endsWith('.top')) {
    final scroll = Scrollable.of(tiles.first.evaluate().single).position;
    scroll.jumpTo(scroll.minScrollExtent);
    await tester.pumpAndSettle();
  }
  // The native codec completes outside the fake test clock. Only painted
  // thumbnails start decoding; never wait for an off-screen row.
  bool ready() {
    var count = 0;
    for (final element in tiles.evaluate()) {
      final tile = element.widget as FileThumbnail;
      if (tile.source.extension != 'png') continue;
      final box = element.renderObject! as RenderBox;
      final viewport = RenderAbstractViewport.of(box) as RenderBox;
      if (!(box.localToGlobal(Offset.zero, ancestor: viewport) & box.size).overlaps(
        Offset.zero & viewport.size,
      )) {
        continue;
      }
      count++;
      if (find.descendant(of: find.byWidget(tile), matching: find.byType(RawImage)).evaluate().isEmpty) {
        return false;
      }
    }
    return count > 0;
  }

  for (var i = 0; i < 120 && !ready(); i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
    await tester.pump(const Duration(milliseconds: 16));
  }
  expect(ready(), isTrue, reason: 'Visible gallery images must be decoded');
}
