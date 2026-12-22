import 'dart:convert';
import 'dart:typed_data';

import 'source.dart';

enum FileKind { image, pdf, audio, video, archive, text, code, markdown, json, table, html, svg, unknown }

/// Why an [FileKind.unknown] preview cannot be shown. A format that has no
/// renderer is unsupported regardless of its size; only a renderable format
/// over the transfer limit is too large.
enum PreviewUnavailable { unsupported, tooLarge }

class Preview {
  Preview(this.file, this.kind, this.data, {this.text, this.truncated = false, this.unavailable});
  final FileSource file;
  final FileKind kind;
  final Uint8List data;
  final String? text;
  final bool truncated;
  final PreviewUnavailable? unavailable;
  Uint8List? get original => truncated ? null : data;
}

const languages = {
  'py': 'python',
  'js': 'javascript',
  'mjs': 'javascript',
  'ts': 'typescript',
  'tsx': 'typescript',
  'jsx': 'javascript',
  'rs': 'rust',
  'dart': 'dart',
  'go': 'go',
  'c': 'cpp',
  'cpp': 'cpp',
  'h': 'cpp',
  'cs': 'cs',
  'java': 'java',
  'kt': 'kotlin',
  'swift': 'swift',
  'rb': 'ruby',
  'sh': 'bash',
  'bash': 'bash',
  'sql': 'sql',
  'yaml': 'yaml',
  'yml': 'yaml',
  'toml': 'ini',
  'ini': 'ini',
  'xml': 'xml',
  'html': 'xml',
  'htm': 'xml',
  'svg': 'xml',
  'json': 'json',
  'jsonl': 'json',
  'css': 'css',
  'php': 'php',
  'lua': 'lua',
  'dockerfile': 'dockerfile',
};

// Binary renderers must opt in by signature, never just a filename. In
// particular an arbitrary .mp4 may actually be a network playlist.
FileKind identify(Uint8List bytes, String ext) {
  final head = latin1.decode(bytes.take(512).toList());
  if (head.startsWith('%PDF-')) return FileKind.pdf;
  if (head.startsWith('\x89PNG\r\n\x1a\n') ||
      head.startsWith('\xff\xd8\xff') ||
      head.startsWith('GIF87a') ||
      head.startsWith('GIF89a') ||
      head.length >= 12 && head.startsWith('RIFF') && head.startsWith('WEBP', 8)) {
    return FileKind.image;
  }
  if (head.startsWith('PK\x03\x04') || head.startsWith('PK\x05\x06')) {
    return {'docx', 'xlsx', 'pptx', 'odt', 'ods', 'odp'}.contains(ext) ? FileKind.unknown : FileKind.archive;
  }
  if (head.startsWith('\x1f\x8b') || head.length >= 262 && head.startsWith('ustar', 257)) {
    return FileKind.archive;
  }
  if (head.length >= 12 && head.startsWith('RIFF') && head.startsWith('WAVE', 8) ||
      head.startsWith('OggS') ||
      head.startsWith('fLaC') ||
      head.startsWith('ID3') ||
      bytes.length >= 2 && bytes[0] == 255 && bytes[1] & 0xe0 == 0xe0) {
    return FileKind.audio;
  }
  if (head.length >= 8 && head.startsWith('ftyp', 4) || head.startsWith('\x1a\x45\xdf\xa3')) {
    return ext == 'm4a' ? FileKind.audio : FileKind.video;
  }
  if (head.contains('\x00')) return FileKind.unknown;
  return switch (ext) {
    'md' || 'markdown' => FileKind.markdown,
    'json' || 'jsonl' => FileKind.json,
    'csv' || 'tsv' => FileKind.table,
    'html' || 'htm' => FileKind.html,
    'svg' => FileKind.svg,
    _ => languages.containsKey(ext) ? FileKind.code : FileKind.text,
  };
}

Future<Preview> loadPreview(FileSource file) async {
  const mib = 1024 * 1024;
  final sample = await file.sample(2 * mib);
  var data = sample.data;
  final kind = identify(data, file.extension);
  Preview unsupported() => Preview(
    file,
    FileKind.unknown,
    data,
    truncated: sample.truncated,
    unavailable: PreviewUnavailable.unsupported,
  );
  if (kind == FileKind.unknown) return unsupported();
  if (const {FileKind.image, FileKind.pdf, FileKind.video, FileKind.audio, FileKind.archive}.contains(kind)) {
    if (sample.truncated) {
      final limit = (kind == FileKind.archive ? 8 : 32) * mib;
      Preview tooLarge() =>
          Preview(file, FileKind.unknown, data, truncated: true, unavailable: PreviewUnavailable.tooLarge);
      if ((file.size ?? 0) > limit) return tooLarge();
      final full = await file.sample(limit);
      data = full.data;
      if (full.truncated) return tooLarge();
      if (identify(data, file.extension) != kind) return unsupported();
    }
    return Preview(file, kind, data);
  }
  try {
    // Do not parse partial JSON, SVG, markup or tables as complete documents.
    if (sample.truncated) {
      var end = data.length;
      while (end > 0 && (data[end - 1] & 0xc0) == 0x80) {
        end--;
      }
      if (end > 0 && data[end - 1] >= 0xc0) data = Uint8List.sublistView(data, 0, end - 1);
    }
    final text = utf8.decode(data);
    return Preview(
      file,
      sample.truncated ? FileKind.text : kind,
      data,
      text: text,
      truncated: sample.truncated,
    );
  } on FormatException {
    return unsupported();
  }
}
