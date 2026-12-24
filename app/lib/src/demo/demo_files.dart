import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:flutter/widgets.dart';

import '../files/viewer.dart';
import '../pages/asset_documents.dart';
import '../session.dart';
import 'demo_session.dart';
import 'fixtures.dart';

/// Scenarios that open a file viewer or a document editor over the chat.
const viewerScenarios = [
  'viewer.model',
  'viewer.image',
  'viewer.gallery',
  'viewer.pdf',
  'viewer.text',
  'viewer.code',
  'viewer.markdown',
  'viewer.table',
  'viewer.archive',
  'viewer.audio',
  'viewer.video',
  'viewer.loading',
  'editor.skill',
  'editor.capsule',
];

void openDemoFile(AppSession session, BuildContext context) {
  if (session is! DemoSession) return;
  final id = session.backend.scenario;
  if (viewerScenarios.contains(id)) session.onScenario(context, id, () => _open(context, id));
}

FileSource _text(String name, String text) => FileSource.memory(name, Uint8List.fromList(utf8.encode(text)));

void _open(BuildContext context, String id) {
  switch (id) {
    case 'editor.skill':
      final draft = AssetDocuments(
        {'': _skill, 'references/guide.md': '# Guide\n\n1. Build\n2. Verify\n'},
        selected: '',
        fixed: {''},
      );
      unawaited(openAssetEditor(context, draft, 'release-review', () async {}));
      return;
    case 'editor.capsule':
      final draft = AssetDocuments(
        {'main.js': _code, 'lib/format.js': _format, 'capsule.json': '{\n  "name": "dashboard"\n}\n'},
        selected: 'main.js',
        fixed: {'capsule.json'},
        locked: {'capsule.json'},
      );
      unawaited(openAssetEditor(context, draft, 'dashboard', () async {}));
      return;
  }
  final files = switch (id) {
    'viewer.model' => [_text('crystal.obj', _crystal)],
    'viewer.image' => [FileSource.memory('cover.png', previewBytes)],
    'viewer.gallery' => [
      FileSource.memory('cover.png', previewBytes),
      FileSource.memory('chart.png', previewBytes),
      _text('review-2026-12-19.md', _markdown),
    ],
    'viewer.pdf' => [_text('release-notes.pdf', _pdf())],
    'viewer.text' => [_text('notes.txt', 'Release notes\n\nBuild completed.\nAll checks passed.')],
    'viewer.code' => [_text('main.js', _code)],
    'viewer.markdown' => [_text('review-2026-12-19.md', _markdown)],
    'viewer.table' => [_text('builds.csv', _csv())],
    'viewer.archive' => [FileSource.memory('release.zip', _zip())],
    'viewer.audio' => [FileSource.memory('tone.ogg', base64Decode(_tone))],
    'viewer.video' => [FileSource.memory('clip.webm', base64Decode(_clip))],
    _ => [FileSource('release-notes.pdf', () => Completer<List<int>>().future, size: 48213)],
  };
  viewFile(context, files[id == 'viewer.gallery' ? 1 : 0], gallery: files.length > 1 ? files : null);
}

String _csv() {
  const platforms = ['web', 'android', 'ios', 'windows'];
  final rows = [for (var i = 1; i <= 120; i++) '${platforms[i % 4]},$i,${i % 7 == 0 ? 'failed' : 'passed'}'];
  return 'platform,build,status\n${rows.join('\n')}\n';
}

Uint8List _zip() {
  final archive = Archive()
    ..addFile(ArchiveFile.string('README.md', '# Release'))
    ..addFile(ArchiveFile.string('dist/app.js', _code))
    ..addFile(ArchiveFile.string('dist/assets/logo.svg', '<svg/>'));
  return Uint8List.fromList(ZipEncoder().encode(archive));
}

const _skill = '''# Release review

Check **every** platform before tagging.

- Web
- Mobile
- Desktop

See [the guide](references/guide.md).
''';

const _format = 'export const pad = (n) => String(n).padStart(2, "0");\n';

const _code = r'''import { pad } from './lib/format.js';

/// Summarise the latest builds for the dashboard.
export default async function summary(api) {
  const builds = await api.list('builds', { limit: 20 });
  const failed = builds.filter((b) => b.status === 'failed');
  const now = new Date();
  return {
    total: builds.length,
    failed: failed.length,
    updated: `${pad(now.getHours())}:${pad(now.getMinutes())}`,
  };
}
''';

const _markdown = '''## Release review

- **Build** complete
- Review translations

| Platform | Status |
| --- | --- |
| Web | Ready |
| Mobile | Pending |

```dart
void main() => runApp(const App());
```
''';

// Two pages of searchable text, no external fixture.
String _pdf() {
  const content = 'BT /F1 16 Tf 25 460 Td (Release notes) Tj ET';
  final body = StringBuffer('%PDF-1.4\n');
  final offsets = <int>[];
  for (final entry in [
    '<< /Type /Catalog /Pages 2 0 R >>',
    '<< /Type /Pages /Kids [3 0 R 4 0 R] /Count 2 >>',
    for (var i = 0; i < 2; i++) '<< /Type /Page /Parent 2 0 R /MediaBox [0 0 400 520] /Resources << /Font << /F1 5 0 R >> >> /Contents 6 0 R >>',
    '<< /Type /Font /Subtype /Type1 /BaseFont /Helvetica >>',
    '<< /Length ${content.length} >>\nstream\n$content\nendstream',
  ]) {
    offsets.add(body.length);
    body.writeln('${offsets.length} 0 obj\n$entry\nendobj');
  }
  final start = body.length;
  body.writeln('xref\n0 7\n0000000000 65535 f ');
  for (final offset in offsets) {
    body.writeln('${offset.toString().padLeft(10, '0')} 00000 n ');
  }
  body.writeln('trailer\n<< /Root 1 0 R /Size 7 >>\nstartxref\n$start\n%%EOF');
  return body.toString();
}

const _tone =
    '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';
const _clip =
    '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';

const _crystal = """v 0 1.25 0
v 0.6 0.55 0
v 0.3 0.55 0.52
v -0.3 0.55 0.52
v -0.6 0.55 0
v -0.3 0.55 -0.52
v 0.3 0.55 -0.52
v 0.6 -0.55 0
v 0.3 -0.55 0.52
v -0.3 -0.55 0.52
v -0.6 -0.55 0
v -0.3 -0.55 -0.52
v 0.3 -0.55 -0.52
v 0 -1.25 0
f 1 3 2
f 1 4 3
f 1 5 4
f 1 6 5
f 1 7 6
f 1 2 7
f 2 3 9 8
f 3 4 10 9
f 4 5 11 10
f 5 6 12 11
f 6 7 13 12
f 7 2 8 13
f 14 8 9
f 14 9 10
f 14 10 11
f 14 11 12
f 14 12 13
f 14 13 8
""";
