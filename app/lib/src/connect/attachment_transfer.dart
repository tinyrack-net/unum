part of 'read_client.dart';

const _maxFileBytes = 32 * 1024 * 1024; // unum_proto::client::MAX_FILE_BYTES
final _discard = RegExp('^/api/attachments/($_uuid)\$');

Map<String, Object> _attachmentFields(http.Request request) {
  final url = request.url;
  if (request.method == 'DELETE') {
    final match = _discard.firstMatch(url.path);
    if (match == null || url.hasQuery || request.headers.isNotEmpty || request.contentLength != 0) {
      throw _error();
    }
    return {'discard': match[1]!};
  }
  if (request.method != 'POST' ||
      url.path != '/api/attachments' ||
      request.headers.length != 1 ||
      request.headers['content-type'] != 'application/octet-stream' ||
      request.bodyBytes.length > _maxFileBytes ||
      !url.query.startsWith('name=') ||
      url.query.contains('&')) {
    throw _error();
  }
  final String name;
  try {
    name = Uri.decodeQueryComponent(url.query.substring(5));
  } on FormatException {
    throw _error();
  } on ArgumentError {
    throw _error();
  }
  if (name.trim().isEmpty || name == '.' || name == '..' || RegExp(r'[\\/\x00-\x1f\x7f]').hasMatch(name)) {
    throw _error();
  }
  return {'upload': name, 'length': request.bodyBytes.length};
}

final class _Upload {
  _Upload(this.bytes);
  final Uint8List bytes;
  int offset = 0;
  bool queued = false;
  bool finished = false;

  // Don't accept another credit until the serialized writer actually starts this frame.
  ConnectStreamFrame credit(int id) {
    if (queued || finished) throw _error();
    queued = true;
    final start = offset;
    offset = (start + connectStreamMaxPayload).clamp(start, bytes.length);
    return ConnectStreamFrame(
      id: id,
      kind: start == offset ? ConnectStreamKind.finish : ConnectStreamKind.data,
      payload: bytes.sublist(start, offset),
    );
  }

  void sent(ConnectStreamKind kind) {
    queued = false;
    finished = kind == ConnectStreamKind.finish;
  }
}
