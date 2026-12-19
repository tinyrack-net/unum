import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:pasteboard/pasteboard.dart';
import 'package:share_plus/share_plus.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';

class _Pending {
  _Pending(this.name);
  final String name;
  Uint8List? image;
  ChatAttachment? uploaded;
  String? error;
}

/// One draft, not shared across conversations. An upload may finish after
/// the chip has gone away; discard that result instead of resurrecting it.
class DraftAttachments extends ChangeNotifier {
  DraftAttachments(this.api);
  final CoreApi api;
  final _pending = <_Pending>[];
  int _generation = 0;
  bool get ready => _pending.every((a) => a.uploaded != null);
  bool get hasFiles => _pending.isNotEmpty;
  List<ChatAttachment> take() {
    final sent = _pending.map((a) => a.uploaded!).toList();
    _pending.clear();
    _generation++;
    return sent;
  }

  void _discard(ChatAttachment a) {
    // The server also expires abandoned uploads, including failed deletes.
    unawaited(api.discardAttachment(a.id).catchError((Object _) {}));
  }

  void clear() {
    _generation++;
    for (final a in _pending) {
      if (a.uploaded != null) _discard(a.uploaded!);
    }
    _pending.clear();
  }

  @override
  void dispose() {
    clear();
    super.dispose();
  }

  void _remove(_Pending a) {
    _pending.remove(a);
    if (a.uploaded != null) _discard(a.uploaded!);
    notifyListeners();
  }

  Future<void> pick(Future<List<XFile>> Function() picker) async {
    final generation = _generation;
    try {
      final files = await picker();
      if (_generation == generation) await add(files);
    } catch (_) {
      if (_generation != generation) return;
      _pending.add(_Pending(currentMessages.chatAttach)..error = currentMessages.commonSomethingWentWrong);
      notifyListeners();
    }
  }

  Future<void> paste() => pick(() async {
    final bytes = await Pasteboard.image;
    if (bytes != null) return [XFile.fromData(bytes, name: 'clipboard.png', mimeType: 'image/png')];
    if (kIsWeb) return [];
    return (await Pasteboard.files()).map((path) => XFile(path)).toList();
  });
  Future<void> add(List<XFile> files) async {
    if (files.isEmpty) return;
    if (files.length + _pending.length > 10) {
      _pending.add(_Pending(currentMessages.chatAttach)..error = currentMessages.chatLimit);
      notifyListeners();
      return;
    }
    final batch = files.map((f) => _Pending(f.name)).toList();
    _pending.addAll(batch);
    notifyListeners();
    for (final (index, file) in files.indexed) {
      final a = batch[index];
      if (!_pending.contains(a)) continue;
      try {
        final image = RegExp(r'\.(png|jpe?g|gif|webp)$', caseSensitive: false).hasMatch(file.name);
        if (await file.length() > (image ? 20 : 32) * 1024 * 1024) {
          a.error = currentMessages.chatLimit;
        } else {
          final data = await file.readAsBytes();
          if (!_pending.contains(a)) continue;
          if (image) {
            a.image = data;
            notifyListeners();
          }
          final uploaded = await api.uploadAttachment(file.name, data);
          if (!_pending.contains(a)) {
            _discard(uploaded);
            continue;
          }
          a.uploaded = uploaded;
        }
      } catch (_) {
        a.error = currentMessages.commonSomethingWentWrong;
      }
      if (_pending.contains(a)) notifyListeners();
    }
  }

  List<Widget> chips(BuildContext context) => [
    for (final a in _pending)
      TRChatAttachment(
        name: a.name,
        uploading: a.uploaded == null && a.error == null,
        error: a.error,
        image: a.image == null ? null : MemoryImage(a.image!),
        onRemove: () => _remove(a),
        removeLabel: context.l10n.commonRemove,
      ),
  ];
  Widget menu(BuildContext context) {
    final l = context.l10n;
    return TRMenu.icon(
      label: l.chatAttach,
      icon: const Icon(LucideIcons.plus),
      menuChildren: [
        TRMenuItem(onPressed: () => pick(() => ImagePicker().pickMultiImage()), child: Text(l.chatPhoto)),
        if (!kIsWeb && [TargetPlatform.android, TargetPlatform.iOS].contains(defaultTargetPlatform))
          TRMenuItem(
            onPressed: () => pick(() async {
              final f = await ImagePicker().pickImage(source: ImageSource.camera);
              return [?f];
            }),
            child: Text(l.chatCamera),
          ),
        TRMenuItem(onPressed: () => pick(() => openFiles()), child: Text(l.settingsFiles)),
      ],
    );
  }
}

class SentAttachment extends StatefulWidget {
  const SentAttachment(this.api, this.file, {super.key});
  final CoreApi api;
  final ChatAttachment file;
  @override
  State<SentAttachment> createState() => _SentAttachmentState();
}

class _SentAttachmentState extends State<SentAttachment> {
  late final image = widget.file.isImage ? widget.api.attachmentBytes(widget.file.id) : null;
  bool saving = false;
  bool failed = false;

  Future<void> download() async {
    if (saving) return;
    setState(() {
      saving = true;
      failed = false;
    });
    try {
      final file = widget.file;
      final mobile = !kIsWeb && [TargetPlatform.android, TargetPlatform.iOS].contains(defaultTargetPlatform);
      final location = mobile ? null : await getSaveLocation(suggestedName: file.name);
      if (!mobile && location == null) return;
      final bytes = await (image ?? widget.api.attachmentBytes(file.id));
      final data = XFile.fromData(Uint8List.fromList(bytes), name: file.name, mimeType: file.mime);
      if (mobile) {
        if (!mounted) return;
        final box = context.findRenderObject()! as RenderBox;
        await SharePlus.instance.share(
          ShareParams(
            files: [data],
            fileNameOverrides: [file.name],
            sharePositionOrigin: box.localToGlobal(Offset.zero) & box.size,
          ),
        );
      } else {
        await data.saveTo(location!.path);
      }
    } catch (_) {
      failed = true;
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<List<int>>(
    future: image,
    builder: (context, snapshot) {
      final preview = snapshot.hasData ? MemoryImage(Uint8List.fromList(snapshot.data!)) : null;
      final file = widget.file;
      final size = file.size < 1024 ? '${file.size} B' : '${(file.size / 1024).toStringAsFixed(1)} KiB';
      return ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: TRMeasurements.overlayWidthSm),
        child: TRCard(
          padding: TRCardPadding.none,
          semanticContainer: false,
          child: TRNavigationRow(
            disclosure: false,
            label: Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            description: Text(failed ? context.l10n.coreDownloadFailed : size),
            leading: preview == null
                ? const Icon(LucideIcons.fileText)
                : ClipRRect(
                    borderRadius: const BorderRadius.all(TRRadii.small),
                    child: SizedBox.square(
                      dimension: TRControlMetrics.heightOf(TRUiSize.lg),
                      child: Image(image: preview, fit: BoxFit.cover),
                    ),
                  ),
            onPressed: preview == null
                ? (widget.api.config.backend == null ? download : null)
                : () => showTRDialog<void>(
                    context: context,
                    builder: (_) => TRDialog(
                      title: Text(file.name),
                      content: InteractiveViewer(maxScale: 4, child: Image(image: preview)),
                    ),
                  ),
            trailing: TRIconButton(
              appearance: TRAppearance.ghost,
              label: context.l10n.chatDownload,
              icon: const Icon(LucideIcons.download),
              onPressed: saving || widget.api.config.backend != null ? null : download,
            ),
          ),
        ),
      );
    },
  );
}
