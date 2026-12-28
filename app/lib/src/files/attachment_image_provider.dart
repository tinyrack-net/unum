part of 'thumbnail.dart';

// Cache keys must not hold a CoreApi (and therefore credentials) alive.
// Each authenticated client has its own namespace, even on the same server.
typedef _ThumbnailKey = ({Object scope, String id});
final _scopes = Expando<_ThumbnailScope>();

class _ThumbnailScope {
  final token = Object();
  final ids = <String>{};
  bool closed = false;

  _ThumbnailKey key(String id) => (scope: token, id: id);

  void track(String id) {
    // Flutter owns eviction. Periodically prune our logout index as well.
    if (ids.length >= 128 && ids.length % 64 == 0) {
      ids.removeWhere((id) => imageCache.statusForKey(key(id)).untracked);
    }
    ids.add(id);
  }
}

/// Retire a session, or forget a deleted attachment without disturbing other
/// images (including those belonging to a different signed-in client).
void evictAttachmentThumbnails(CoreApi api, [String? id]) {
  final scope = _scopes[api];
  if (scope == null) return;
  if (id != null) {
    scope.ids.remove(id);
    imageCache.evict(scope.key(id));
    return;
  }
  scope.closed = true;
  for (final id in scope.ids) {
    imageCache.evict(scope.key(id));
  }
  scope.ids.clear();
}

Future<ui.Image?> _decodeThumbnail(Future<Uint8List?> Function() read) async {
  final bytes = await read().timeout(const Duration(seconds: 15));
  if (bytes == null || bytes.length > 4 * 1024 * 1024 || !isStillRaster(bytes)) return null;
  return _firstFrame(bytes);
}

/// Only immutable, authenticated raster derivatives. Never promote a range
/// read, original, arbitrary FileSource or a failed preview into this cache.
class _AttachmentImageProvider extends ImageProvider<_ThumbnailKey> {
  _AttachmentImageProvider(this.scope, String id, this.read) : key = scope.key(id);
  final _ThumbnailScope scope;
  final _ThumbnailKey key;
  final Future<Uint8List?> Function() read;

  static _AttachmentImageProvider? forFile(FileSource source) {
    final info = source.attachmentInfo;
    final read = source.thumbnail;
    if (info == null || read == null || info.file.removal != null || !_raster(source)) return null;
    return _AttachmentImageProvider(_scopes[info.api] ??= _ThumbnailScope(), info.file.id, read);
  }

  @override
  Future<_ThumbnailKey> obtainKey(ImageConfiguration configuration) => SynchronousFuture(key);

  @override
  ImageStreamCompleter loadImage(_ThumbnailKey key, ImageDecoderCallback decode) {
    scope.track(key.id);
    return OneFrameImageStreamCompleter(_load());
  }

  Future<ImageInfo> _load() async {
    final image = await _decodeThumbnail(read);
    if (image == null) throw const FormatException('Unavailable thumbnail');
    return ImageInfo(image: image);
  }

  // A completed stream delivers a cloned handle synchronously. The caller
  // owns that handle independently of cache eviction and other listeners.
  ui.Image? peek() {
    if (scope.closed || !imageCache.statusForKey(key).keepAlive) return null;
    ui.Image? hit;
    final stream = resolve(ImageConfiguration.empty);
    final listener = ImageStreamListener((info, _) => hit = info.image);
    stream.addListener(listener);
    stream.removeListener(listener);
    return hit;
  }

  Future<ui.Image?> frame() {
    if (scope.closed) return Future.value();
    final result = Completer<ui.Image?>();
    final stream = resolve(ImageConfiguration.empty);
    late final ImageStreamListener listener;
    listener = ImageStreamListener(
      (info, _) {
        stream.removeListener(listener);
        if (scope.closed || !scope.ids.contains(key.id)) {
          info.dispose();
          result.complete(null);
        } else {
          result.complete(info.image);
        }
      },
      onError: (_, _) {
        stream.removeListener(listener);
        imageCache.evict(key);
        scope.ids.remove(key.id);
        result.complete(null);
      },
    );
    stream.addListener(listener);
    return result.future;
  }
}
