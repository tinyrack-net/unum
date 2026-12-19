import 'dart:typed_data';

import 'package:http/http.dart' as http;

import '../core_client.dart';

/// A capability, not a URL. No global name-based cache: shared names may be
/// replaced and identical IDs can belong to different accounts or servers.
class FileSource {
  FileSource(this.name, this._read, {this.size, this.mime, this.prefix});
  factory FileSource.attachment(CoreApi api, ChatAttachment file) => FileSource(
    file.name,
    () => api.attachmentBytes(file.id),
    size: file.size,
    mime: file.mime,
    prefix: (end) => api.fileRange(attachment: file.id, end: end),
  );
  factory FileSource.shared(CoreApi api, String name) => FileSource(
    name,
    () => api.downloadFile(name),
    prefix: (end) => api.fileRange(shared: name, end: end),
  );
  factory FileSource.memory(String name, Uint8List data) =>
      FileSource(name, () async => data, size: data.length);
  final String name;
  final String? mime;
  final int? size;
  final Future<List<int>> Function() _read;
  final Future<http.Response> Function(int end)? prefix;
  String get extension => name.split('.').last.toLowerCase();

  Future<Uint8List> read() async {
    final data = await _read();
    return data is Uint8List ? data : Uint8List.fromList(data);
  }

  /// One extra byte distinguishes a complete document from an excerpt even
  /// when the browser does not expose Content-Range.
  Future<({Uint8List data, bool truncated})> sample(int limit) async {
    final fetch = prefix;
    final bytes = fetch == null || (size != null && size! <= limit)
        ? await read()
        : (await fetch(limit)).bodyBytes;
    return (
      data: bytes.length > limit ? Uint8List.sublistView(bytes, 0, limit) : bytes,
      truncated: bytes.length > limit,
    );
  }
}

String byteLabel(int n) => n < 1024
    ? '$n B'
    : n < 1048576
    ? '${(n / 1024).toStringAsFixed(1)} KiB'
    : '${(n / 1048576).toStringAsFixed(1)} MiB';

// Never dispatch scripts, executables, shortcuts or unknown extensions to
// the OS. Unknown formats still have explicit Save and mobile Share actions.
bool canHandOff(String name) => RegExp(
  r'^[^\\/:*?"<>|\x00-\x1f\u202a-\u202e\u2066-\u2069]+\.(pdf|png|jpe?g|gif|webp|bmp|heic|avif|tiff?|svg|txt|log|md|json|csv|tsv|docx?|pptx?|xlsx?|od[stp]|rtf|epub|zip|tar|gz|7z|rar|psd|ai|blend|mp3|ogg|opus|m4a|flac|wav|mp4|m4v|mkv|mov|webm)$',
  caseSensitive: false,
).hasMatch(name);
