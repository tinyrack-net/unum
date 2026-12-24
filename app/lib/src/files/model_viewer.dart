import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show rootBundle;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../pages/pod_browser.dart' show StaticHtmlSurface, podBrowserAvailable;
import 'blend_thumbnail.dart';
import 'preview.dart';
import 'viewer_controls.dart';

// Never pass compressed input to the importer's unbounded decompressor.
String _encode((String, Uint8List) input) {
  final (ext, bytes) = input;
  if (ext != 'blend') return base64Encode(bytes);
  // The transfer cap applies to the original, not the expanded scene.
  const limit = 256 << 20;
  final magic = ByteData.sublistView(bytes);
  var raw = bytes;
  if (magic.getUint16(0) == 0x1f8b) {
    raw = const GZipDecoder().decodeBytes(bytes, verify: true, maxOutputSize: limit);
  } else if (magic.getUint32(0) == 0x28b52ffd) {
    raw = ZstdDecoder(maxWindowSize: limit).decodeBytes(bytes, verify: true, maxOutputSize: limit);
  }
  if (raw.length < 12 || !String.fromCharCodes(raw, 0, 7).startsWith('BLENDER')) {
    throw const FormatException();
  }
  return base64Encode(raw);
}

/// The document is bundled code plus inert base64, never attachment markup.
/// No viewer API, URL, file name or token is passed to the child frame.
Future<String> modelDocument(Preview preview, Uint8List? poster, String error) async {
  final ext = preview.file.extension;
  if (!modelExtensions.contains(ext) || preview.kind != FileKind.model) throw const FormatException();
  final input = (ext, preview.data);
  final data = preview.data.length < 65536 && ext != 'blend' ? _encode(input) : await compute(_encode, input);
  final script = await rootBundle.loadString('assets/model/viewer.js');
  final image = poster == null ? '' : '<img alt="" src="data:image/png;base64,${base64Encode(poster)}">';
  return '''<style>
body{margin:0;overflow:hidden;background:#f6f7f9;color:#334155;font:14px system-ui}
@media(prefers-color-scheme:dark){body{background:#17191e;color:#cbd5e1}}
canvas{display:block} #status{position:fixed;inset:0;display:grid;place-content:center;justify-items:center;gap:12px;text-align:center}
img{max-width:90vw;max-height:65vh}
</style>
<div id="status">$image<span>3D…</span><span hidden>${const HtmlEscape().convert(error)}</span></div>
<script id="source" data-format="$ext" type="application/octet-stream">$data</script>
<script>${script.replaceAll('</script>', r'<\/script>')}</script>''';
}

class ModelViewer extends StatefulWidget {
  const ModelViewer(this.preview, this.chrome, {super.key});
  final Preview preview;
  final ViewerChrome chrome;
  @override
  State<ModelViewer> createState() => _ModelViewerState();
}

class _ModelViewerState extends State<ModelViewer> {
  Uint8List? poster;
  String? document;
  bool failed = false;
  bool interacting = false;
  int generation = 0;

  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() async {
    final p = widget.preview;
    try {
      if (p.file.extension == 'blend') {
        final image = await blendThumbnail(p.data);
        if (!mounted) return;
        if (image != null) setState(() => poster = image);
      }
      final available = await podBrowserAvailable();
      if (!mounted) return;
      if (!available) {
        setState(() => failed = true);
        return;
      }
      final html = await modelDocument(p, poster, context.l10n.viewerModelUnavailable);
      if (mounted) setState(() => document = html);
    } catch (_) {
      if (mounted) setState(() => failed = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final html = document;
    Widget fallback(bool error) => Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        spacing: TRLayoutGap.group,
        children: [
          if (poster != null) Flexible(child: Image.memory(poster!, fit: BoxFit.contain)),
          if (error) Text(l.viewerModelUnavailable, textAlign: TextAlign.center) else const TRSpinner(),
        ],
      ),
    );
    final gallery = widget.chrome.gallery;
    final overlay =
        !kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.windows || defaultTargetPlatform == TargetPlatform.linux);
    final canToggle = html != null && gallery != null && !overlay;
    final browsing = canToggle && !interacting;
    void toggle() => setState(() => interacting = !interacting);

    final scaffold = ViewerScaffold(
      chrome: widget.chrome,
      preview: widget.preview,
      // Keep the viewport mounted across mode changes so the model retains its camera.
      swipe: html == null || canToggle,
      middle: html == null
          ? null
          : Text(
              browsing ? l.viewerModelBrowse : l.viewerModelDrag,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
      actions: [
        if (canToggle)
          TRViewerAction(
            label: browsing ? l.viewerModelInteract : l.viewerModelDone,
            icon: browsing ? LucideIcons.hand : LucideIcons.check,
            onPressed: toggle,
          ),
        if (html != null)
          TRViewerAction(
            label: l.viewerModelReset,
            icon: LucideIcons.rotateCcw,
            onPressed: () => setState(() => generation++),
          ),
      ],
      body: html == null
          ? fallback(failed)
          : GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: browsing ? toggle : null,
              onHorizontalDragUpdate: canToggle && interacting ? (_) {} : null,
              child: IgnorePointer(
                ignoring: browsing,
                child: StaticHtmlSurface(
                  key: ValueKey(generation),
                  document: html,
                  dark: Theme.of(context).brightness == Brightness.dark,
                  interactive: true,
                  pointerEnabled: !browsing,
                  model: true,
                  fallback: fallback(true),
                ),
              ),
            ),
    );
    // Native desktop overlays own their rectangle; let touch drags on the rails page files.
    if (overlay && html != null && gallery?.motion != null) {
      return gallery!.motion!.swipeTarget(gallery.index, widget.preview, scaffold);
    }
    return scaffold;
  }
}
