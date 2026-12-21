import 'dart:async';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';

import '../files/viewer.dart';
import '../files/preview.dart' show languages;

import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';

String screenshotName(String extension) => 'screenshot-${DateTime.now().microsecondsSinceEpoch}.$extension';

class _Pending {
  _Pending(this.name);
  final String name;
  Uint8List? image;
  ChatAttachment? file;
  bool checking = false;
  String? error;
}

/// One draft, not shared across conversations. An upload may finish after
/// the chip has gone away; discard that result instead of resurrecting it.
class DraftAttachments extends ChangeNotifier {
  DraftAttachments(this.api);
  final CoreApi api;
  final _pending = <_Pending>[];
  int _generation = 0;
  // Core sweeps unclaimed uploads after 24 hours (attachments::PENDING_TTL).
  // Keep the original deadline across take/putBack without retaining sent files.
  static final _deadlines = Expando<int>();
  static const _ttl = Duration(hours: 24);
  static int get _now => DateTime.now().millisecondsSinceEpoch;
  static int _deadline(ChatAttachment file) => _deadlines[file] ??= _now + _ttl.inMilliseconds;

  Future<void>? _previousPaste;
  int _reading = 0;
  bool get ready => _reading == 0 && _pending.every((a) => a.file != null && !a.checking && a.error == null);
  bool get hasFiles => _pending.isNotEmpty;

  List<Map<String, dynamic>> toJson() => [
    for (final a in _pending)
      if (a.file case final file?)
        {
          'id': file.id,
          'name': file.name,
          'mime': file.mime,
          'size': file.size,
          'width': ?file.width,
          'height': ?file.height,
          'expires_at': _deadline(file),
        },
  ];

  void restore(List<dynamic> files) {
    final ids = _pending.map((a) => a.file?.id).toSet();
    final batch = <_Pending>[];
    final now = _now;
    for (final json in files) {
      if (_pending.length + batch.length >= 10) break;
      if (json is! Map<String, dynamic>) continue;
      final expires = json['expires_at'];
      if (expires is! int || expires <= now || expires > now + _ttl.inMilliseconds) continue;
      final ChatAttachment file;
      try {
        file = ChatAttachment.fromJson(json);
      } on TypeError {
        continue;
      }
      // IDs become path segments in CoreApi, including on DELETE.
      if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(file.id) ||
          file.removal != null ||
          file.size <= 0 ||
          !ids.add(file.id)) {
        continue;
      }
      _deadlines[file] = expires;
      batch.add(
        _Pending(file.name)
          ..file = file
          ..checking = true,
      );
    }
    if (batch.isEmpty) return;
    _pending.addAll(batch);
    notifyListeners();
    for (final a in batch) {
      unawaited(_validate(a));
    }
  }

  Future<void> _validate(_Pending a) async {
    final file = a.file!;
    try {
      // Check existence without downloading the file. Only claim at send
      // time can determine whether another client already sent it.
      await api.fileRange(attachment: file.id, end: 0).timeout(const Duration(seconds: 15));
    } on ApiException catch (e) {
      if (e.status == 404 || e.status == 410) {
        if (_pending.remove(a)) notifyListeners();
        return;
      }
      a.error = currentMessages.commonSomethingWentWrong;
    } catch (_) {
      // Preserve the reference on transient failures for the next restore.
      a.error = currentMessages.commonSomethingWentWrong;
    }
    if (!_pending.contains(a)) return;
    if (_deadline(file) <= _now) _pending.remove(a);
    a.checking = false;
    notifyListeners();
  }

  void putBack(List<ChatAttachment> files) {
    final ids = _pending.map((a) => a.file?.id).toSet();
    final batch = [
      for (final file in files)
        if (ids.add(file.id)) _Pending(file.name)..file = file,
    ];
    if (batch.isEmpty) return;
    _pending.insertAll(0, batch);
    notifyListeners();
  }

  List<ChatAttachment> take() {
    if (!ready) throw StateError('Attachments are not ready');
    final sent = _pending.map((a) => a.file!).toList();
    _pending.clear();
    _invalidateReads();
    return sent;
  }

  void _discard(ChatAttachment a) {
    // The server also expires abandoned uploads, including failed deletes.
    unawaited(api.discardAttachment(a.id).catchError((Object _) {}));
  }

  void _invalidateReads() {
    _generation++;
    _previousPaste = null;
    _reading = 0;
  }

  void clear() {
    _invalidateReads();
    for (final a in _pending) {
      if (a.file != null) _discard(a.file!);
    }
    _pending.clear();
  }

  /// Release local state without deleting references saved with the draft.
  void detach() {
    _invalidateReads();
    _pending.clear();
    super.dispose();
  }

  @override
  void dispose() {
    clear();
    super.dispose();
  }

  void _remove(_Pending a) {
    if (!_pending.remove(a)) return;
    if (a.file != null) _discard(a.file!);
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

  // Start each clipboard read immediately, but commit results in paste order
  // even if the first bitmap takes longer to decode. add() reserves its
  // chips synchronously; removing a chip need not wait for network I/O.
  Future<void> readPaste(Future<List<XFile>> Function() reader) async {
    final generation = _generation;
    final previous = _previousPaste;
    final turn = Completer<void>();
    _previousPaste = turn.future;
    _reading++;
    notifyListeners();
    try {
      final files = await reader().whenComplete(() async => await previous);
      if (generation == _generation) unawaited(add(files));
    } catch (_) {
      if (generation == _generation) {
        _pending.add(_Pending(currentMessages.chatAttach)..error = currentMessages.commonSomethingWentWrong);
      }
    } finally {
      turn.complete();
      if (generation == _generation) {
        _reading--;
        if (_reading == 0) _previousPaste = null;
        notifyListeners();
      }
    }
  }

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
          _deadline(uploaded);
          a.file = uploaded;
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
        uploading: a.checking || (a.file == null && a.error == null),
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
  late final image = widget.file.removal == null && widget.file.isImage ? source.read() : null;
  IconData get icon => switch (source.extension) {
    'zip' || 'tar' || 'gz' || 'tgz' => LucideIcons.fileArchive,
    'csv' || 'tsv' || 'xlsx' => LucideIcons.fileSpreadsheet,
    'mp4' || 'webm' || 'mov' => LucideIcons.fileVideo2,
    'mp3' || 'wav' || 'flac' || 'ogg' || 'm4a' => LucideIcons.fileMusic,
    _ => languages.containsKey(source.extension) ? LucideIcons.fileCode : LucideIcons.fileText,
  };
  bool saving = false;
  late final source = FileSource.attachment(widget.api, widget.file);
  Future<void> download(Uint8List? original) async {
    if (saving) return;
    setState(() => saving = true);
    try {
      await exportFile(context, source, original: original);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<Uint8List>(
    future: image,
    builder: (context, snapshot) {
      if (widget.file.removal case final reason?) {
        return TRNavigationRow(
          disclosure: false,
          leading: const Icon(LucideIcons.fileX),
          label: Text(widget.file.name),
          description: Text(reason == 'expired' ? context.l10n.filesExpired : context.l10n.filesRemoved),
        );
      }
      final preview = snapshot.hasData ? MemoryImage(snapshot.data!) : null;
      final file = widget.file;
      final size = byteLabel(file.size);
      return ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: TRMeasurements.overlayWidthSm),
        child: TRCard(
          padding: TRCardPadding.none,
          semanticContainer: false,
          child: TRNavigationRow(
            disclosure: false,
            label: Text(file.name, maxLines: 1, overflow: TextOverflow.ellipsis),
            description: Text(size),
            leading: preview == null
                ? Icon(icon)
                : ClipRRect(
                    borderRadius: const BorderRadius.all(TRRadii.small),
                    child: SizedBox.square(
                      dimension: TRControlMetrics.heightOf(TRUiSize.lg),
                      child: Image(
                        image: ResizeImage.resizeIfNeeded(128, null, preview),
                        fit: BoxFit.cover,
                        errorBuilder: (_, _, _) => const Icon(LucideIcons.file),
                      ),
                    ),
                  ),
            onPressed: () => viewFile(
              context,
              snapshot.data == null
                  ? source
                  : FileSource(file.name, () async => snapshot.data!, size: file.size, mime: file.mime),
            ),
            trailing: TRIconButton(
              appearance: TRAppearance.ghost,
              label: mobileShare ? context.l10n.viewerShare : context.l10n.chatDownload,
              icon: const Icon(LucideIcons.download),
              onPressed: saving || widget.api.config.backend != null ? null : () => download(snapshot.data),
            ),
          ),
        ),
      );
    },
  );
}
