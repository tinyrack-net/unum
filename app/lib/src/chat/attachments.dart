import 'dart:async';
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:image_picker/image_picker.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../files/thumbnail.dart';
import '../files/viewer.dart';
import '../files/preview.dart' show languages, modelExtensions;
import '../l10n/localization.dart';
import '../text_roles.dart';
import 'chat_layout.dart';

String screenshotName(String extension) => 'screenshot-${DateTime.now().microsecondsSinceEpoch}.$extension';

class _Pending {
  _Pending(this.name);
  final String name;
  Uint8List? image;
  Uint8List? thumbnail;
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
  static const _limit = 10;
  int _generation = 0;
  // Core sweeps unclaimed uploads after 24 hours (attachments::PENDING_TTL).
  // Keep the original deadline across take/putBack without retaining sent files.
  static final _deadlines = Expando<int>();
  static const _ttl = Duration(hours: 24);
  static int get _now => DateTime.now().millisecondsSinceEpoch;
  static int _deadline(ChatAttachment file) => _deadlines[file] ??= _now + _ttl.inMilliseconds;

  Future<void>? _previousPaste;
  int _reading = 0;
  bool get ready =>
      _pending.length <= _limit &&
      _reading == 0 &&
      _pending.every((a) => a.file != null && !a.checking && a.error == null);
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
          if (file.isReference) 'reference': true else 'expires_at': _deadline(file),
        },
  ];

  void restore(List<dynamic> files) {
    final ids = _pending.map((a) => a.file?.id).toSet();
    final batch = <_Pending>[];
    final now = _now;
    for (final json in files) {
      if (_pending.length + batch.length >= _limit) break;
      if (json is! Map<String, dynamic>) continue;
      final reference = json['reference'] == true;
      final expires = json['expires_at'];
      if (!reference && (expires is! int || expires <= now || expires > now + _ttl.inMilliseconds)) continue;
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
      if (!reference) _deadlines[file] = expires as int;
      batch.add(
        _Pending(file.name)
          ..file = reference ? ChatAttachment.reference(file) : file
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
    if (!file.isReference && _deadline(file) <= _now) _pending.remove(a);
    a.checking = false;
    notifyListeners();
    if (a.error == null) unawaited(_loadThumbnail(a));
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
    for (final a in batch) {
      unawaited(_loadThumbnail(a));
    }
  }

  List<ChatAttachment> take() {
    if (!ready) throw StateError('Attachments are not ready');
    final sent = _pending.map((a) => a.file!).toList();
    _pending.clear();
    _invalidateReads();
    return sent;
  }

  void _discard(ChatAttachment a) {
    if (a.isReference) return;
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

  bool _hasRoom(int count) {
    if (_pending.length + count <= _limit) return true;
    if (!_pending.any((a) => a.error == currentMessages.chatLimit)) {
      _pending.add(_Pending(currentMessages.chatAttach)..error = currentMessages.chatLimit);
      notifyListeners();
    }
    return false;
  }

  void addReference(ChatAttachment file) {
    if (file.removal != null || _pending.any((a) => a.file?.id == file.id) || !_hasRoom(1)) return;
    final pending = _Pending(file.name)..file = ChatAttachment.reference(file);
    _pending.add(pending);
    notifyListeners();
    unawaited(_loadThumbnail(pending));
  }

  // A chip can use a bounded thumbnail, but gallery and export must always
  // open the original. Preview availability never gates submission.
  Future<void> _loadThumbnail(_Pending pending) async {
    final file = pending.file!;
    if (!file.isReference || !file.isImage || !_pending.contains(pending)) return;
    final bytes = await api.attachmentThumbnail(file.id);
    if (bytes == null || !_pending.contains(pending)) return;
    pending.thumbnail = bytes;
    notifyListeners();
  }

  Future<void> add(List<XFile> files) async {
    if (files.isEmpty || !_hasRoom(files.length)) return;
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

  void _preview(BuildContext context, _Pending selected) {
    // Build the gallery on demand: uploads and removals can finish while the
    // composer is open. Do not offer failed or unvalidated references.
    final sources = {
      for (final a in _pending)
        if (!a.checking && a.error == null && a.file != null)
          a: a.image == null
              ? FileSource.attachment(api, a.file!)
              : FileSource(
                  a.name,
                  () async => a.image!,
                  size: a.image!.length,
                  mime: a.file!.mime,
                  canExport: api.config.backend == null,
                ),
    };
    if (sources[selected] case final source?) {
      viewFile(context, source, gallery: sources.values.toList());
    }
  }

  List<Widget> chips(BuildContext context) => [
    for (final a in _pending)
      TRChatAttachment(
        name: a.name,
        uploading: a.checking || (a.file == null && a.error == null),
        error: a.error,
        image: switch (a.image ?? a.thumbnail) {
          final bytes? => MemoryImage(bytes),
          null => null,
        },
        onOpen: a.checking || a.error != null || a.file == null ? null : () => _preview(context, a),
        onRemove: () => _remove(a),
        removeLabel: context.l10n.commonRemove,
      ),
  ];
  void pickFiles() => pick(() => openFiles());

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
        TRMenuItem(onPressed: pickFiles, child: Text(l.settingsFiles)),
      ],
    );
  }
}

/// A single user message or a contiguous run of assistant files.
class AttachmentGrid extends StatefulWidget {
  const AttachmentGrid(
    this.api,
    this.files, {
    this.alignment = WrapAlignment.start,
    this.onAttach,
    super.key,
  });
  final CoreApi api;
  final List<ChatAttachment> files;
  final WrapAlignment alignment;
  final ValueChanged<ChatAttachment>? onAttach;

  @override
  State<AttachmentGrid> createState() => _AttachmentGridState();
}

class _AttachmentGridState extends State<AttachmentGrid> {
  // Snapshots deserialize new objects for the same immutable attachments.
  // Keep each occurrence distinct, including repeated references in one row.
  List<FileSource?> sources = [];

  static Object _identity(ChatAttachment f) =>
      (f.id, f.name, f.mime, f.size, f.width, f.height, f.isReference);

  @override
  void initState() {
    super.initState();
    _sync();
  }

  @override
  void didUpdateWidget(AttachmentGrid oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!identical(oldWidget.api, widget.api)) {
      sources = [];
    } else if (listEquals(oldWidget.files, widget.files)) {
      return;
    }
    _sync();
  }

  void _sync() {
    final available = <Object, List<FileSource>>{};
    for (final source in sources.whereType<FileSource>()) {
      final file = source.attachmentInfo!.file;
      (available[_identity(file)] ??= []).add(source);
    }
    sources = widget.files
        .map((file) {
          if (file.removal != null) return null;
          final matches = available[_identity(file)];
          if (matches != null && matches.isNotEmpty) return matches.removeAt(0);
          return FileSource.attachment(widget.api, file);
        })
        .toList(growable: false);
  }

  // Balance rows (e.g. six files in two rows of three rather than five
  // plus one). Keep a trio together even in a phone-sized reading column.
  ({double width, int columns}) _layout(double width) {
    final count = widget.files.length;
    if (count == 1 && const {'html', 'htm'}.contains(sources.single?.extension)) {
      return (width: math.min(width, TRMeasurements.measureXl), columns: 1);
    }
    if (count == 1) return (width: math.min(width, TRMeasurements.measureMd), columns: 1);
    const gap = ChatLayout.attachmentGridGap;
    const minWidth = TRMeasurements.measureMd / 2;
    final capacity = ((width + gap) ~/ (minWidth + gap)).clamp(1, count);
    final rows = (count / capacity).ceil();
    final columns = (count / rows).ceil();
    return (width: math.min(TRMeasurements.measureSm, (width + gap) / columns - gap), columns: columns);
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      if (widget.files.isEmpty) return const SizedBox.shrink();
      final (:width, :columns) = _layout(constraints.maxWidth);
      final gallery = sources.whereType<FileSource>().toList(growable: false);
      final end = widget.alignment == WrapAlignment.end;
      return Align(
        alignment: widget.alignment == WrapAlignment.end
            ? AlignmentDirectional.centerEnd
            : AlignmentDirectional.centerStart,
        widthFactor: 1,
        heightFactor: 1,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: end ? CrossAxisAlignment.end : CrossAxisAlignment.start,
          spacing: ChatLayout.attachmentGridGap,
          children: [
            for (var i = 0; i < widget.files.length; i += columns)
              Row(
                mainAxisSize: MainAxisSize.min,
                spacing: ChatLayout.attachmentGridGap,
                children: [
                  for (var j = i; j < i + columns && j < widget.files.length; j++)
                    SizedBox(
                      key: sources[j] == null ? ValueKey(j) : ObjectKey(sources[j]),
                      width: width,
                      child: _AttachmentTile(
                        widget.files[j],
                        sources[j],
                        gallery,
                        single: widget.files.length == 1,
                        onAttach: widget.onAttach,
                      ),
                    ),
                ],
              ),
          ],
        ),
      );
    },
  );
}

class _AttachmentTile extends StatefulWidget {
  const _AttachmentTile(this.file, this.source, this.gallery, {required this.single, required this.onAttach});
  final ValueChanged<ChatAttachment>? onAttach;
  final bool single;
  final ChatAttachment file;
  final FileSource? source;
  final List<FileSource> gallery;

  @override
  State<_AttachmentTile> createState() => _AttachmentTileState();
}

class _AttachmentTileState extends State<_AttachmentTile> {
  IconData _icon(FileSource source) => switch (source.extension) {
    final ext when modelExtensions.contains(ext) => LucideIcons.box,
    'zip' || 'tar' || 'gz' || 'tgz' => LucideIcons.fileArchive,
    'csv' || 'tsv' || 'xlsx' => LucideIcons.fileSpreadsheet,
    'mp4' || 'webm' || 'mov' => LucideIcons.fileVideo2,
    'mp3' || 'wav' || 'flac' || 'ogg' || 'm4a' => LucideIcons.fileMusic,
    _ => languages.containsKey(source.extension) ? LucideIcons.fileCode : LucideIcons.fileText,
  };
  bool saving = false;
  Future<void> download(FileSource source, [FileExport action = FileExport.download]) async {
    if (saving) return;
    setState(() => saving = true);
    try {
      await exportFile(context, source, action: action);
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final file = widget.file;
    final source = widget.source;
    final l = context.l10n;
    final colors = context.tinyrackTheme;
    final image = file.isImage || file.mime.startsWith('image/');
    final status = switch (file.removal) {
      null => null,
      'expired' => l.filesExpired,
      _ => l.filesRemoved,
    };
    final html = const {'html', 'htm'}.contains(source?.extension);
    final ratio = html
        ? 1.0
        : widget.single && file.isImage && (file.height ?? 0) > 0
        ? (file.width! / file.height!).clamp(1.0, 2.0)
        : 4 / 3;
    final preview = AspectRatio(
      aspectRatio: ratio,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: ColoredBox(
              color: colors.surfaceMuted,
              child: source == null
                  ? Icon(LucideIcons.fileX, color: colors.textMuted)
                  : FileThumbnail(
                      source: source,
                      renderHtml: html,
                      fallback: Icon(image ? LucideIcons.image : _icon(source), color: colors.textMuted),
                    ),
            ),
          ),
          if (!image || status != null)
            Padding(
              padding: const EdgeInsets.symmetric(
                horizontal: TRLayoutGap.inline,
                vertical: TRLayoutGap.caption,
              ),
              child: AppText.tag(status ?? file.name, truncate: true),
            ),
        ],
      ),
    );
    if (source == null) {
      return Semantics(
        label: file.name,
        child: TRCard.media(child: preview),
      );
    }
    void open() => ConversationGallery.open(context, source, widget.gallery);
    return Actions(
      actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => open())},
      child: TRContextMenu(
        menuChildren: [
          TRMenuItem(onPressed: open, child: Text(l.chatView)),
          if (widget.onAttach case final attach?)
            TRMenuItem(onPressed: () => attach(file), child: Text(l.chatAttachToMessage)),
          if (source.canExport)
            TRMenuItem(
              onPressed: saving ? null : () => download(source),
              child: Text(mobileShare ? l.viewerShare : l.chatDownload),
            ),
          if (source.canExport && androidDownload)
            TRMenuItem(
              onPressed: saving ? null : () => download(source, FileExport.share),
              child: Text(l.viewerShare),
            ),
        ],
        child: Builder(
          builder: (context) => MouseRegion(
            cursor: SystemMouseCursors.click,
            child: Semantics(
              button: true,
              label: file.name,
              child: TRPressTarget(
                onTap: open,
                child: ExcludeSemantics(
                  child: TRCard.media(focused: Focus.of(context).hasFocus, child: preview),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
