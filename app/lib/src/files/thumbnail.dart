import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart' show SynchronousFuture;
import 'package:flutter_svg/flutter_svg.dart';
import 'package:markdown/markdown.dart' as md;
import 'package:material_ui/material_ui.dart';
import 'package:pdfrx/pdfrx.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../text_roles.dart';
import '../pages/capsule_browser.dart' show StaticHtmlSurface;
import 'blend_thumbnail.dart';
import 'static_html.dart';
import 'documents.dart';
import 'file_layout.dart';
import 'preview.dart';
import 'source.dart';
import 'thumbnail_media.dart';

part 'thumbnail_document.dart';
part 'attachment_image_provider.dart';

/// Inert content only. The caller owns the bounds, label and interaction.
class FileThumbnail extends StatelessWidget {
  const FileThumbnail({
    super.key,
    required this.source,
    required this.fallback,
    this.renderHtml = false,
    this.fit = BoxFit.contain,
  });
  final BoxFit fit;
  final bool renderHtml;
  final FileSource source;
  final Widget fallback;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: IgnorePointer(
      child: ClipRect(
        child: SizedBox.expand(child: _Content(this, key: ObjectKey(source))),
      ),
    ),
  );
}

class _Content extends StatefulWidget {
  const _Content(this.thumbnail, {super.key});
  final FileThumbnail thumbnail;
  @override
  State<_Content> createState() => _ContentState();
}

// Slivers may build and lay out many children in their cache extent. Only
// enqueue on paint, and drop queued items when their capability goes away.
class _OnPaint extends CustomPainter {
  _OnPaint(this.start);
  final VoidCallback start;
  @override
  void paint(Canvas canvas, Size size) {
    if (!size.isEmpty) start();
  }

  @override
  bool shouldRepaint(_OnPaint oldDelegate) => false;
}

class _ContentState extends State<_Content> {
  static final _pending = Queue<_ContentState>();
  static int _active = 0;
  bool _started = false;
  ui.Image? _image;
  Widget? _document;

  late final _AttachmentImageProvider? _provider;

  @override
  void initState() {
    super.initState();
    _provider = _AttachmentImageProvider.forFile(widget.thumbnail.source);
    // A warm frame must be visible on the very first build. Never start I/O
    // during layout: cache misses still go through the on-paint queue.
    _image = _provider?.peek();
  }

  void _start() {
    if (_started) return;
    _started = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _pending.add(this);
      _drain();
    });
  }

  static void _drain() {
    while (_active < 3 && _pending.isNotEmpty) {
      _active++;
      unawaited(
        _pending.removeFirst()._load().whenComplete(() {
          _active--;
          _drain();
        }),
      );
    }
  }

  Future<void> _load() async {
    try {
      final file = widget.thumbnail.source;
      if (oversizedText(file)) return;
      if (widget.thumbnail.renderHtml && (file.size ?? 0) > maxHtmlThumbnailBytes) return;
      const probe = 4096;
      const binary = 4 * 1024 * 1024;
      final size = file.size;
      final cached = file.thumbnail;
      if (cached != null && (_raster(file) || supportsAudioWaveform(file.name, file.mime))) {
        try {
          final provider = _provider;
          _image = provider == null ? await _decodeThumbnail(cached) : await provider.frame();
        } catch (_) {
          // The optional thumbnail may not exist on this server.
        }
        if (!mounted) {
          _image?.dispose();
          return;
        }
        if (_image != null) {
          setState(() {});
          return;
        }
      }
      if (_provider?.scope.closed == true) return;
      // A source without a range reader must declare a bounded size.
      if (file.prefix == null && (size == null || size > binary)) return;
      if (file.extension == 'blend') {
        if (file.prefix == null && size! > blendHeaderLimit) return;
        final header = await file.sample(blendHeaderLimit).timeout(const Duration(seconds: 15));
        if (!mounted) return;
        final png = await blendThumbnail(header.data);
        if (!mounted || png == null) return;
        final image = await _firstFrame(png);
        if (!mounted) {
          image.dispose();
          return;
        }
        setState(() => _image = image);
        return;
      }
      final sample = await file
          .sample(file.prefix == null ? binary : probe)
          .timeout(const Duration(seconds: 15));
      if (!mounted || sample.data.isEmpty) return;
      var data = sample.data;
      final kind = identify(data, file.extension);
      final limit = switch (kind) {
        FileKind.pdf || FileKind.image => binary,
        FileKind.html when widget.thumbnail.renderHtml => maxHtmlThumbnailBytes,
        FileKind.svg => 64 * 1024,
        FileKind.archive => 1024 * 1024,
        FileKind.unknown || FileKind.model => 0,
        FileKind.audio || FileKind.video => mediaHeaderLimit,
        _ => probe,
      };
      if (limit == 0) return;
      if (kind == FileKind.audio || kind == FileKind.video) {
        if (sample.truncated && file.prefix != null && needsMediaHeader(data)) {
          final header = await file.sample(limit).timeout(const Duration(seconds: 15));
          if (!mounted || identify(header.data, file.extension) != kind) return;
          data = header.data;
        }
        final media = mediaThumbnail(data);
        if (media == null) return;
        if (media.artwork case final bytes?) {
          _image = await _firstFrame(bytes);
        } else if (media.details != null) {
          _document = _MediaInfo(media);
        }
      } else if (limit == probe) {
        // A text playlist disguised as media is not a media preview.
        if (kind == FileKind.text && _mediaHint(file)) return;
        _document = _excerpt(data, kind, file.extension, sample.truncated);
      } else {
        if ((size ?? 0) > limit || data.length > limit) return;
        if (sample.truncated) {
          if (file.prefix == null) return;
          final full = await file.sample(limit).timeout(const Duration(seconds: 15));
          if (!mounted || full.truncated || identify(full.data, file.extension) != kind) return;
          data = full.data;
        }
        if (size != null && data.length != size) return;
        switch (kind) {
          case FileKind.html:
            final text = utf8.decode(data);
            final document = staticHtml(text);
            final fallback = Builder(builder: (_) => _blocks(htmlBlocks(text)) ?? widget.thumbnail.fallback);
            _document = Builder(
              builder: (context) {
                final dark = Theme.of(context).brightness == Brightness.dark;
                return StaticHtmlSurface(
                  key: ValueKey(dark),
                  dark: dark,
                  document: document,
                  thumbnail: true,
                  fallback: fallback,
                );
              },
            );
          case FileKind.image:
            _image = await _firstFrame(data);
          case FileKind.pdf:
            _image = await _firstPage(data);
          case FileKind.svg:
            _image = await _vector(utf8.decode(data));
          case FileKind.archive:
            _document = _listing(data);
          default:
            return;
        }
      }
      if (!mounted) {
        _image?.dispose();
        return;
      }
      setState(() {});
    } catch (_) {
      // Unsupported, malformed, locked or no longer accessible. Keep the
      // caller's fallback and never expose decoder errors or file contents.
    }
  }

  @override
  void dispose() {
    _pending.remove(this);
    _image?.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (_image != null) return RawImage(image: _image, fit: widget.thumbnail.fit);
    return _document ?? CustomPaint(painter: _OnPaint(_start), child: widget.thumbnail.fallback);
  }
}

bool _mediaHint(FileSource file) =>
    file.mime?.startsWith('audio/') == true ||
    file.mime?.startsWith('video/') == true ||
    const {'mp3', 'wav', 'aac', 'm4a', 'ogg', 'opus', 'flac'}.contains(file.extension) ||
    const {'mp4', 'm4v', 'webm', 'mov', 'mkv', 'avi'}.contains(file.extension) ||
    const {'m3u', 'm3u8', 'pls', 'mpd'}.contains(file.extension);

bool _raster(FileSource file) {
  final mime = file.mime?.split(';').first.trim().toLowerCase();
  if (mime != null && mime.isNotEmpty && mime != 'application/octet-stream') {
    return const {'image/jpeg', 'image/png', 'image/webp', 'image/gif'}.contains(mime);
  }
  return const {'jpg', 'jpeg', 'png', 'webp', 'gif'}.contains(file.extension);
}

class _MediaInfo extends StatelessWidget {
  const _MediaInfo(this.media);
  final MediaThumbnail media;

  @override
  Widget build(BuildContext context) {
    final label = FittedBox(
      fit: BoxFit.scaleDown,
      child: AppText.label(media.details!, align: TRTextAlign.center),
    );
    final peaks = media.peaks;
    if (peaks == null) return label;
    return Column(
      children: [
        Expanded(
          flex: 2,
          child: SizedBox.expand(
            child: CustomPaint(painter: _Waveform(peaks, context.tinyrackTheme.infoForeground)),
          ),
        ),
        Expanded(child: label),
      ],
    );
  }
}

class _Waveform extends CustomPainter {
  const _Waveform(this.peaks, this.color);
  final List<double> peaks;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final step = size.width / peaks.length;
    final center = size.height / 2;
    final bars = Path();
    final paint = Paint()
      ..style = PaintingStyle.stroke
      ..color = color
      ..strokeWidth = step * 0.75;
    for (var i = 0; i < peaks.length; i++) {
      final x = (i + .5) * step;
      final height = math.max(.5, peaks[i] * center);
      bars
        ..moveTo(x, center - height)
        ..lineTo(x, center + height);
    }
    canvas.drawPath(bars, paint);
  }

  @override
  bool shouldRepaint(_Waveform oldDelegate) => peaks != oldDelegate.peaks || color != oldDelegate.color;
}

/// Bounded first frame for an adjacent gallery page. No fallback to the
/// original when the server provides a derivative capability.
Future<ui.Image?> galleryThumbnail(FileSource file) async {
  try {
    final provider = _AttachmentImageProvider.forFile(file);
    if (provider != null) return await provider.frame();
    final cached = file.thumbnail;
    if (cached == null && (file.size == null || file.size! > 256 * 1024)) return null;
    final bytes = await (cached ?? file.read)().timeout(const Duration(seconds: 15));
    if (bytes == null ||
        bytes.length > 4 * 1024 * 1024 ||
        identify(bytes, file.extension) != FileKind.image) {
      return null;
    }
    return await _firstFrame(bytes);
  } catch (_) {
    return null;
  }
}

const _edge = 480;

Future<ui.Image> _firstFrame(Uint8List bytes) async {
  final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
  // This API owns the buffer and supplies dimensions even on web, where
  // ImageDescriptor.width/height throw for encoded images.
  final codec = await ui.instantiateImageCodecWithSize(
    buffer,
    getTargetSize: (w, h) {
      if (w <= 0 || h <= 0 || w > 16384 || h > 16384 || w * h > 24000000) {
        throw const FormatException();
      }
      final scale = math.min(1.0, _edge / math.max(w, h));
      return ui.TargetImageSize(width: (w * scale).ceil(), height: (h * scale).ceil());
    },
  );
  try {
    return (await codec.getNextFrame()).image;
  } finally {
    codec.dispose();
  }
}

Future<ui.Image?> _firstPage(Uint8List bytes) async {
  await pdfrxFlutterInitialize();
  final pdf = await PdfDocument.openData(bytes, useProgressiveLoading: true);
  try {
    final page = pdf.pages.first;
    final scale = _edge / math.max(page.width, page.height);
    final w = (page.width * scale).ceil(), h = (page.height * scale).ceil();
    if (w <= 0 || h <= 0 || w > _edge + 1 || h > _edge + 1) return null;
    return await page.renderForDisplay(
      width: w,
      height: h,
      fullWidth: w.toDouble(),
      fullHeight: h.toDouble(),
      annotationRenderingMode: PdfAnnotationRenderingMode.none,
      priority: PdfPageRenderPriority.low,
    );
  } finally {
    await pdf.dispose();
  }
}

Future<ui.Image?> _vector(String source) async {
  if (!passiveSvg(source)) return null;
  final vector = await vg.loadPicture(SvgStringLoader(source), null);
  try {
    if (vector.size.isEmpty || !vector.size.isFinite) return null;
    final scale = _edge / vector.size.longestSide;
    final size = vector.size * scale;
    if (!size.isFinite || size.isEmpty) return null;
    final recorder = ui.PictureRecorder();
    Canvas(recorder)
      ..scale(scale)
      ..drawPicture(vector.picture);
    final picture = recorder.endRecording();
    try {
      return await picture.toImage(size.width.ceil(), size.height.ceil());
    } finally {
      picture.dispose();
    }
  } finally {
    vector.picture.dispose();
  }
}
