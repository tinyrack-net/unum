import 'dart:convert';
import 'dart:typed_data';

import 'source.dart';

enum FileKind {
  image,
  pdf,
  audio,
  video,
  archive,
  text,
  code,
  markdown,
  json,
  table,
  html,
  svg,
  model,
  unknown,
}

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

const modelExtensions = {'obj', 'stl', 'ply', 'glb', 'gltf', 'blend', 'fbx'};

// Binary renderers must opt in by signature, never just a filename. In
// particular an arbitrary .mp4 may actually be a network playlist.
FileKind identify(Uint8List bytes, String ext, {int? length}) {
  final head = latin1.decode(bytes.take(512).toList());
  if (ext == 'blend' &&
          (RegExp(r'^BLENDER(?:[_-][vV][0-9]{3}|17-01v[0-9]{4})').hasMatch(head) ||
              head.startsWith('\x28\xb5\x2f\xfd') ||
              head.startsWith('\x1f\x8b')) ||
      ext == 'glb' && head.startsWith('glTF\x02\x00\x00\x00') ||
      ext == 'fbx' &&
          (head.startsWith('Kaydara FBX Binary') ||
              head.contains('FBXHeaderExtension:') ||
              head.trimLeft().startsWith('; FBX')) ||
      ext == 'ply' && (head.startsWith('ply\n') || head.startsWith('ply\r\n')) ||
      ext == 'stl' &&
          (head.trimLeft().startsWith('solid') ||
              bytes.length >= 84 &&
                  ByteData.sublistView(bytes).getUint32(80, Endian.little) * 50 + 84 ==
                      (length ?? bytes.length))) {
    return FileKind.model;
  }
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
  if (ext == 'obj' || ext == 'gltf' && head.trimLeft().startsWith('{')) return FileKind.model;
  return textKind(ext);
}

FileKind textKind(String ext) => switch (ext) {
  'md' || 'markdown' => FileKind.markdown,
  'json' || 'jsonl' => FileKind.json,
  'csv' || 'tsv' => FileKind.table,
  'html' || 'htm' => FileKind.html,
  'svg' => FileKind.svg,
  _ => languages.containsKey(ext) ? FileKind.code : FileKind.text,
};

const maxTextBytes = 5 * 1024 * 1024;
const maxRichBytes = 512 * 1024;
const maxHtmlThumbnailBytes = 2 * 1024 * 1024;
const maxHtmlBytes = 32 * 1024 * 1024;
const maxHtmlDepth = 256;
const maxHtmlNodes = 131072;

int _textLimit(FileSource file) => textKind(file.extension) == FileKind.html ? maxHtmlBytes : maxTextBytes;

// Unknown extensions still need a signature probe: they may be binary.
bool oversizedText(FileSource file) =>
    !modelExtensions.contains(file.extension) &&
    (file.size ?? 0) > _textLimit(file) &&
    (textKind(file.extension) != FileKind.text ||
        const {'txt', 'log', 'text'}.contains(file.extension) ||
        file.mime?.startsWith('text/') == true ||
        file.mime == 'application/json');

Future<Preview> loadPreview(FileSource file) async {
  const mib = 1024 * 1024;
  Preview tooLarge() => Preview(
    file,
    FileKind.unknown,
    Uint8List(0),
    truncated: true,
    unavailable: PreviewUnavailable.tooLarge,
  );
  if (oversizedText(file)) return tooLarge();
  // Probe only the signature of a large file with an ambiguous extension.
  final textLimit = _textLimit(file);
  final sample = await file.sample((file.size ?? 0) > textLimit ? 512 : textLimit);
  var data = sample.data;
  final kind = identify(data, file.extension, length: file.size);
  Preview unsupported() => Preview(
    file,
    FileKind.unknown,
    data,
    truncated: sample.truncated,
    unavailable: PreviewUnavailable.unsupported,
  );
  if (kind == FileKind.unknown) return unsupported();
  if (const {
    FileKind.image,
    FileKind.pdf,
    FileKind.video,
    FileKind.audio,
    FileKind.archive,
    FileKind.model,
  }.contains(kind)) {
    if (sample.truncated) {
      final limit = (kind == FileKind.archive ? 8 : 32) * mib;
      if ((file.size ?? 0) > limit) return tooLarge();
      final full = await file.sample(limit);
      data = full.data;
      if (full.truncated) return tooLarge();
      if (identify(data, file.extension) != kind) return unsupported();
    }
    return Preview(file, kind, data);
  }
  if (sample.truncated) return tooLarge();
  try {
    final text = utf8.decode(data);
    final limit = kind == FileKind.html ? maxHtmlBytes : maxRichBytes;
    return Preview(file, data.length > limit ? FileKind.text : kind, data, text: text);
  } on FormatException {
    return unsupported();
  }
}
