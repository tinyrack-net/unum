import '../collection_viewport.dart';
import '../command_lane.dart';
import '../action_roles.dart';

import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';
import '../core_client.dart';
import '../files/file_conversation.dart';
import '../files/file_layout.dart';
import '../files/thumbnail.dart';
import '../files/viewer.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart' show pageMaxWidth;
import 'settings_page.dart' show SettingsCategory;

extension on FileGridDensity {
  String label(AppLocalizations l) => switch (this) {
    FileGridDensity.small => l.filesSmall,
    FileGridDensity.medium => l.filesMedium,
    FileGridDensity.large => l.filesLarge,
  };
}

enum _Filter {
  received,
  sent,
  document,
  image,
  video,
  audio,
  archive,
  other,
  kept,
  soon,
  deleted;

  static const formats = [document, image, video, audio, archive, other];
  String label(AppLocalizations l) => switch (this) {
    received => l.filesReceived,
    sent => l.filesSent,
    document => l.filesDocuments,
    image => l.filesImages,
    video => l.filesVideos,
    audio => l.filesAudio,
    archive => l.filesArchives,
    other => l.filesOther,
    kept => l.filesKept,
    soon => l.filesSoon,
    deleted => l.filesDeletedChat,
  };
  IconData get icon => switch (this) {
    image => LucideIcons.image,
    video => LucideIcons.fileVideo2,
    audio => LucideIcons.fileMusic,
    archive => LucideIcons.fileArchive,
    document => LucideIcons.fileText,
    _ => LucideIcons.file,
  };
  static _Filter format(ChatAttachment file) {
    final ext = file.name.split('.').last.toLowerCase();
    if (file.mime.startsWith('image/') ||
        const {'png', 'jpg', 'jpeg', 'gif', 'svg', 'webp', 'bmp', 'heic', 'avif', 'tiff'}.contains(ext)) {
      return image;
    }
    if (file.mime.startsWith('video/') || const {'mov', 'webm', 'mp4', 'avi', 'mkv', 'm4v'}.contains(ext)) {
      return video;
    }
    if (file.mime.startsWith('audio/') ||
        const {'wav', 'mp3', 'flac', 'ogg', 'm4a', 'opus', 'aac'}.contains(ext)) {
      return audio;
    }
    if (const {'zip', '7z', 'rar', 'gz', 'bz2', 'tar', 'tgz', 'xz'}.contains(ext)) return archive;
    if (file.mime.startsWith('text/') ||
        const {
          'pdf',
          'txt',
          'doc',
          'docx',
          'xls',
          'xlsx',
          'ppt',
          'pptx',
          'csv',
          'tsv',
          'odt',
          'ods',
          'odp',
          'md',
          'json',
          'html',
          'rtf',
          'xml',
          'hwp',
          'hwpx',
        }.contains(ext)) {
      return document;
    }
    return other;
  }
}

bool _expiresSoon(FileTransfer t) =>
    t.expiresAt?.isBefore(DateTime.now().add(const Duration(days: 7))) ?? false;

class _FilterPanel extends StatelessWidget {
  const _FilterPanel(this.draft);
  final ValueNotifier<Set<_Filter>> draft;

  @override
  Widget build(BuildContext context) => ValueListenableBuilder(
    valueListenable: draft,
    builder: (context, selected, _) {
      final l = context.l10n;
      Widget group(String label, List<_Filter> options, {bool exclusive = false}) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        spacing: TRLayoutGap.heading,
        children: [
          AppText.support(label),
          TRActionGroup(
            children: [
              for (final f in options)
                TRToggle(
                  pressed: selected.contains(f),
                  onPressedChange: (on) {
                    final next = {...selected};
                    if (exclusive) next.removeAll(options);
                    if (on) {
                      next.add(f);
                    } else {
                      next.remove(f);
                    }
                    draft.value = next;
                  },
                  child: Text(f.label(l)),
                ),
            ],
          ),
        ],
      );
      return TRFlowColumn.fields(
        children: [
          group(l.filesDirection, [_Filter.received, _Filter.sent], exclusive: true),
          group(l.filesType, _Filter.formats),
          group(l.filesRetentionStatus, [_Filter.kept, _Filter.soon], exclusive: true),
          group(l.filesStatus, [_Filter.deleted]),
        ],
      );
    },
  );
}

String _bytes(int bytes) {
  var value = bytes.toDouble();
  for (final unit in ['B', 'KiB', 'MiB', 'GiB', 'TiB']) {
    if (value < 1024 || unit == 'TiB') return '${value.toStringAsFixed(unit == 'B' ? 0 : 1)} $unit';
    value /= 1024;
  }
  throw StateError('invalid file size');
}

class FilesSettings extends StatefulWidget {
  const FilesSettings({
    required this.session,
    this.leading,
    this.viewer = false,
    this.autofocus = false,
    super.key,
  });
  final AppSession session;
  final Widget? leading;
  final bool viewer, autofocus;
  @override
  State<FilesSettings> createState() => _FilesState();
}

// Index only contiguous day boundaries. A selection/hover rebuild must not
// regroup, date-format or allocate a FileSource for every downloaded file.
class _FileRows {
  final _days = <({DateTime date, int start})>[];
  final _ends = <int>[];
  List<FileTransfer> _items = const [];
  int _columns = 0;
  int get length => _ends.lastOrNull ?? 0;

  void update(List<FileTransfer> items, int columns) {
    if (identical(items, _items) && _columns == columns) return;
    if (!identical(items, _items)) {
      // A continuation shares the old prefix by identity; a refresh decodes
      // new transfer instances and therefore rebuilds the boundary index.
      final append =
          _items.isNotEmpty &&
          items.length > _items.length &&
          identical(items.first, _items.first) &&
          identical(items[_items.length - 1], _items.last);
      if (!append) _days.clear();
      for (var i = append ? _items.length : 0; i < items.length; i++) {
        final date = items[i].sentAt;
        if (_days.isEmpty || !DateUtils.isSameDay(date, _days.last.date)) _days.add((date: date, start: i));
      }
      _items = items;
    }
    _columns = columns;
    _ends.clear();
    var total = 0;
    for (var d = 0; d < _days.length; d++) {
      total += (_end(d) - _days[d].start + columns - 1) ~/ columns;
      _ends.add(total);
    }
  }

  int _end(int d) => d + 1 < _days.length ? _days[d + 1].start : _items.length;
  int _firstRow(int d) => d == 0 ? 0 : _ends[d - 1];
  int _dayFor(int value, {required bool row}) {
    var lo = 0, hi = _ends.length;
    while (lo < hi) {
      final mid = (lo + hi) ~/ 2;
      if ((row ? _ends[mid] : _end(mid)) <= value) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    return lo;
  }

  int rowOf(FileTransfer target) {
    final i = _items.indexOf(target);
    if (i < 0) return -1;
    final day = _dayFor(i, row: false);
    return _firstRow(day) + (i - _days[day].start) ~/ _columns;
  }

  ({DateTime? date, int start, int end}) operator [](int row) {
    final day = _dayFor(row, row: true);
    final offset = row - _firstRow(day);
    return (
      date: offset == 0 ? _days[day].date : null,
      start: _days[day].start + offset * _columns,
      end: _end(day),
    );
  }
}

class _FilesState extends State<FilesSettings> with CommandLane, SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  CoreApi get api => widget.session.api;
  FileTimeline? timeline;
  Set<_Filter> filters = {};
  late bool searching = widget.autofocus;
  final search = TextEditingController();
  final popup = TRPopoverController();
  final _filterDraft = ValueNotifier(<_Filter>{});
  void _syncFilterDraft() {
    // The trigger can open through its own controller or keyboard activation.
    if (popup.isOpen) _filterDraft.value = {...filters};
  }

  @override
  void dispose() {
    scroll.dispose();
    search.dispose();
    popup.removeListener(_syncFilterDraft);
    popup.dispose();
    _filterDraft.dispose();
    super.dispose();
  }

  FileQuery request = const FileQuery();
  bool pendingSearch = false, appending = false, appendFailed = false;
  int generation = 0;

  void updateFilters(Set<_Filter> value) => changeSearch(query, value);
  void updateQuery(String value) => changeSearch(value.trim().toLowerCase(), filters);

  void changeSearch(String term, Set<_Filter> value) {
    final names = value.map((f) => f.name).toList()..sort();
    if (term == query && request.filters == names.join(',')) return;
    setState(() {
      resetPosition();
      clearSelection();
      query = term;
      filters = value;
      request = FileQuery(
        q: term,
        filters: names.join(','),
        deletedLabel: term.isEmpty ? '' : context.l10n.filesDeletedChat,
      );
      generation++;
      timeline = null;
      rows.update(const [], 1);
      appendFailed = appending = false;
      pendingSearch = busy;
    });
    if (!busy) refresh();
  }

  Widget filterButton() {
    final l = context.l10n;
    // The surrounding surface owns alignment and spacing of the two commands.
    Widget actions(VoidCallback apply) => Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      spacing: TRLayoutGap.action,
      children: [
        TRButton(
          appearance: AppAction.auxiliary,
          onPressed: () => _filterDraft.value = {},
          child: Text(l.instructionsReset),
        ),
        TRButton(intent: AppAction.commit, onPressed: apply, child: Text(l.commonApply)),
      ],
    );
    Widget trigger(VoidCallback open) => TRIconButton(
      appearance: AppAction.filter(filters.isNotEmpty),
      label: filters.isEmpty ? l.filesFilters : '${l.filesFilters} ${filters.length}',
      icon: const Icon(LucideIcons.listFilter),
      onPressed: open,
    );
    if (MediaQuery.sizeOf(context).width < TRBreakpoints.compact) {
      return trigger(() async {
        FocusScope.of(context).unfocus();
        _filterDraft.value = {...filters};
        final result = await showTRDrawer<Set<_Filter>>(
          context: context,
          builder: (c) => TRDrawer(
            title: Text(l.filesFilters),
            content: _FilterPanel(_filterDraft),
            actions: actions(() => Navigator.pop(c, _filterDraft.value)),
          ),
        );
        if (mounted && result != null) updateFilters(result);
      });
    }
    return TRPopover(
      controller: popup,
      placement: TRLayerPlacement.bottomEnd,
      title: Text(l.filesFilters),
      trigger: trigger(popup.toggle),
      content: _FilterPanel(_filterDraft),
      actions: actions(() {
        popup.close();
        updateFilters(_filterDraft.value);
      }),
    );
  }

  String query = "";
  bool grid = true;
  bool selecting = false;
  final selected = <String, FileTransfer>{};
  void clearSelection() {
    selected.clear();
    selecting = false;
  }

  void toggle(FileTransfer t) => setState(() {
    selecting = true;
    if (selected.remove(t.file.id) == null) selected[t.file.id] = t;
  });

  bool? _bulkDelete;
  Future<void> bulk({required bool delete}) async {
    if (busy || selected.isEmpty) return;
    final l = context.l10n;
    final targets = selected.values.where((t) => delete || !t.kept).toList();
    if (targets.isEmpty) return;
    if (delete &&
        !await confirm(l.filesConfirmDelete(targets.length), l.filesDeleteWarning, l.commonDelete)) {
      return;
    }
    if (!mounted) return;
    await runThenRead(() async {
      _bulkDelete = delete;
      // A shared file can appear in several chats. Snapshot unique IDs, submit
      // each once, and reconcile even uncertain outcomes with a single read.
      final failed = <String>[];
      for (final t in targets) {
        if (!mounted) return;
        try {
          if (delete) {
            await api.deleteFile(t.file.id);
          } else {
            await api.keepFile(t.file.id, true);
          }
        } on Exception catch (e) {
          if (e is ApiException && e.unauthorized) rethrow;
          failed.add(t.file.name);
        }
      }
      if (!mounted) return;
      clearSelection();
      reconcilingBulk = true;
      if (failed.isNotEmpty) {
        final names = failed.take(3).join(', ');
        partialFailure = l.filesBulkError(
          failed.length,
          failed.length > 3 ? '$names…' : names,
          targets.length,
        );
      }
    }, _read);
  }

  // A partial write is not a failed read. Combine the two reports only
  // after the command lane has determined whether the read needs a retry.
  String? partialFailure;
  bool reconcilingBulk = false;

  @override
  void settled() {
    if (pendingSearch) {
      pendingSearch = false;
      Future.microtask(() {
        if (mounted && !busy) refresh();
      });
    }
    _bulkDelete = null;
    if (!reconcilingBulk) return;
    reconcilingBulk = false;
    if (partialFailure case final report?) {
      // An uncertain partial result can always be reconciled again, never
      // by replaying the bulk command, even when the first read succeeded.
      readFailed(error == null ? report : '$report\n$error', refresh);
      partialFailure = null;
    }
    if (error != null) resetPosition();
  }

  final scroll = ScrollController(keepScrollOffset: false);
  final viewportKey = GlobalKey();
  bool pinched = false;
  FileGridDensity density = FileGridDensity.medium;
  FileTransfer? anchorFile;
  double anchor = 0;
  void resetPosition() {
    anchorFile = null;
    anchor = 0;
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void resize(FileGridDensity next, [Offset? focal]) {
    if (next == density) return;
    final viewport = viewportKey.currentContext?.findRenderObject() as RenderBox?;
    FileTransfer? file;
    double fraction = 0;
    if (viewport != null && scroll.hasClients && scroll.position.extentBefore > 0) {
      final point = focal ?? viewport.size.center(Offset.zero);
      double best = double.infinity;
      // Inspect only laid-out tiles, never instantiate the rest of the gallery.
      void visit(Element element) {
        final tile = element.widget;
        if (tile is! _Tile) {
          element.visitChildren(visit);
          return;
        }
        final box = element.findRenderObject() as RenderBox;
        if (tile.transfer == null || !box.attached || !box.hasSize) return;
        final top = box.localToGlobal(Offset.zero, ancestor: viewport);
        final distance = (top + box.size.center(Offset.zero) - point).distanceSquared;
        if (distance < best) {
          best = distance;
          file = tile.transfer;
          fraction = FileTimelineLayout.anchorFor(top.dy, viewport.size.height);
        }
      }

      viewportKey.currentContext!.visitChildElements(visit);
    }
    setState(() {
      density = next;
      anchorFile = file;
      anchor = fraction;
    });
  }

  Widget viewMenu(AppLocalizations l, bool canSelect) => TRMenu.icon(
    label: l.chatView,
    icon: const Icon(LucideIcons.grid3x3),
    menuChildren: [
      TRMenuItem(
        leadingIcon: Icon(grid ? LucideIcons.list : LucideIcons.layoutGrid),
        onPressed: () => setState(() => grid = !grid),
        child: Text(grid ? l.filesListView : l.filesGridView),
      ),
      TRMenuItem(
        leadingIcon: const Icon(LucideIcons.squareCheck),
        onPressed: canSelect ? () => setState(() => selecting = true) : null,
        child: Text(l.filesSelect),
      ),
      if (grid) ...[
        const TRMenuSeparator(),
        TRMenuGroupLabel(child: Text(l.filesDensity)),
        for (final d in FileGridDensity.values)
          TRMenuRadioItem<FileGridDensity>(
            groupValue: density,
            value: d,
            closeOnActivate: true,
            onChanged: (_) => resize(d),
            child: Text(d.label(l)),
          ),
      ],
    ],
  );

  // Keep thumbnail identity stable across search, filter and layout changes.
  final rows = _FileRows();
  final sources = Expando<FileSource>();
  FileSource source(FileTransfer t) => sources[t] ??= FileSource.attachment(api, t.file, transfer: t);

  @override
  void initState() {
    super.initState();
    popup.addListener(_syncFilterDraft);
    if (widget.viewer) timeline = widget.session.queries.peek(Queries.fileTimeline);
    watchResources(widget.session, {'files'}, () async {
      if (busy) throw const RetryResource();
      await refresh();
      if (error != null) throw const RetryResource();
    });
    refresh();
  }

  Future<void> refresh() => runRead(_read);

  Future<void> _read() async {
    if (!mounted) return;
    final version = ++generation;
    pendingSearch = appending = appendFailed = false;
    final previous = timeline;
    final previousLength = previous?.transfers.length ?? 0;
    final search = request;
    late FileTimeline next;
    try {
      next = !widget.viewer
          ? await api.filePage(summary: true)
          : search.empty
          ? await widget.session.queries.fetch(Queries.fileTimeline)
          : await api.filePage(search: search);
      // Reconcile only the visible prefix, not the entire collection. A live
      // change must not truncate a deep selection or the pinch anchor.
      final added = (next.matches ?? 0) - (previous?.matches ?? 0);
      final target =
          previousLength +
          (previousLength > 0 && added > 0 && (selecting || anchorFile != null) ? added.clamp(0, 200) : 0);
      if (next.transfers.length < target && next.nextCursor != null) {
        final rows = [...next.transfers];
        var cursor = next.nextCursor;
        while (mounted && version == generation && rows.length < target && cursor != null) {
          final page = await api.filePage(
            search: search,
            cursor: cursor,
            limit: (target - rows.length).clamp(1, 200),
          );
          if (page.nextCursor == cursor || (page.transfers.isEmpty && page.nextCursor != null)) {
            throw const FormatException('Invalid file continuation');
          }
          rows.addAll(page.transfers);
          cursor = page.nextCursor;
        }
        next = FileTimeline(
          next.days,
          next.count,
          next.bytes,
          rows,
          matches: next.matches,
          nextCursor: cursor,
        );
      }
    } on Exception catch (e) {
      if (version == generation || e is ApiException && e.unauthorized) rethrow;
      return;
    }
    if (!mounted || version != generation) return;
    timeline = next;
    // Resource updates replace transfer instances. Reconcile both selection
    // and the pinch anchor instead of retaining stale file/retention state.
    if (selected.isNotEmpty) {
      final current = {
        for (final t in next.transfers)
          if (selected.containsKey(t.file.id)) t.file.id: t,
      };
      selected
        ..clear()
        ..addAll(current);
      if (selected.isEmpty) clearSelection();
    }
    if (anchorFile case final old?) {
      anchorFile = next.transfers
          .where((t) => t.transferId == old.transferId && t.file.id == old.file.id && t.sentAt == old.sentAt)
          .firstOrNull;
    }
  }

  Future<void> more() async {
    final data = timeline;
    if (data == null || data.nextCursor == null || busy || appending) return;
    final version = generation;
    setState(() {
      appending = true;
      appendFailed = false;
    });
    try {
      final page = await api.filePage(search: request, cursor: data.nextCursor);
      if (page.nextCursor == data.nextCursor) throw const FormatException('Repeated file cursor');
      if (mounted && version == generation) setState(() => timeline = data.append(page));
    } on Exception catch (e) {
      if (!mounted || version != generation) return;
      if (e is ApiException && e.unauthorized) {
        await widget.session.unauthorized();
      } else {
        setState(() => appendFailed = true);
      }
    } finally {
      if (mounted && version == generation) setState(() => appending = false);
    }
  }

  Future<bool> confirm(String title, String body, String action) =>
      confirmSettingsDanger(context, title: title, description: body, action: action);

  Future<void> changeDays(int? days) async {
    if (days == null || days == timeline?.days) return;
    final l = context.l10n;
    if (days != 0 && !await confirm(l.filesRetention, l.filesRetentionWarning, l.commonApply)) return;
    if (mounted) await runThenRead(() => api.setRetention(days), _read);
  }

  Future<void> remove(ChatAttachment file) async {
    final l = context.l10n;
    if (await confirm(
          l.filesConfirmAction(l.commonDelete, file.name),
          l.filesThisChangesTheSharedFileForAll,
          l.commonDelete,
        ) &&
        mounted) {
      await runThenRead(() => api.deleteFile(file.id), _read);
    }
  }

  Widget selectable(FileTransfer t) =>
      GestureDetector(onLongPress: busy || selecting ? null : () => toggle(t), child: item(t));

  Widget item(FileTransfer t) {
    final l = context.l10n;
    final f = t.file;
    final expires = t.expiresAt;
    final details = [
      t.received ? '↓ ${l.filesReceived}' : '↑ ${l.filesSent}',
      _bytes(f.size),
      DateFormat.jm(l.localeName).format(t.sentAt),
    ].join(' · ');
    final origin = [
      if (t.kept) l.filesKeep,
      if (expires != null && _expiresSoon(t)) l.filesExpires(DateFormat.yMd(l.localeName).format(expires)),
      t.title ?? l.filesDeletedChat,
    ].join(' · ');
    final file = source(t);
    final checked = selected.containsKey(f.id);
    void activate() {
      if (selecting) {
        toggle(t);
      } else {
        final gallery = timeline!.transfers.map(source).toList(growable: false);
        viewFile(
          context,
          file,
          gallery: gallery,
          timeline: (
            search: request,
            cursor: timeline?.nextCursor,
            total: timeline?.matches ?? gallery.length,
          ),
        );
      }
    }

    final open = busy ? null : activate;
    final menu = selecting
        ? TRCheckbox(
            checked: checked,
            semanticLabel: f.name,
            disabled: busy,
            onCheckedChange: (_) => toggle(t),
          )
        : options(t);
    if (grid) {
      return _Tile(
        transfer: t,
        selected: selecting ? checked : null,
        preview: FileThumbnail(
          source: file,
          fallback: Center(child: Icon(_Filter.format(f).icon)),
        ),
        name: f.name,
        details: '$details\n$origin',
        caption: '${t.received ? '↓' : '↑'} ${_bytes(f.size)}',
        status: t.kept
            ? LucideIcons.pin
            : _expiresSoon(t)
            ? LucideIcons.clock
            : null,
        menu: menu,
        open: open,
      );
    }
    return TRNavigationRow(
      selected: checked,
      disclosure: false,
      leading: Icon(_Filter.format(f).icon),
      label: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      description: Text('$details\n$origin', maxLines: 2, overflow: TextOverflow.ellipsis),
      onPressed: open,
      trailing: menu,
    );
  }

  Widget options(FileTransfer t) {
    final l = context.l10n;
    final f = t.file;
    return TRMenu.icon(
      icon: const Icon(LucideIcons.ellipsis),
      label: l.commonOptions(f.name),
      enabled: !busy,
      menuChildren: [
        TRMenuItem(
          leadingIcon: Icon(mobileShare ? LucideIcons.share : LucideIcons.download),
          onPressed: widget.session.isDemo ? null : () => exportFile(context, source(t)),
          child: Text(mobileShare ? l.viewerShare : l.chatDownload),
        ),
        if (androidDownload)
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.share),
            onPressed: widget.session.isDemo
                ? null
                : () => exportFile(context, source(t), action: FileExport.share),
            child: Text(l.viewerShare),
          ),
        if (t.title != null)
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.messageSquare),
            onPressed: () => openFileConversation(context, widget.session, t),
            child: Text(t.title!, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.pin),
          onPressed: () => runThenRead(() => api.keepFile(f.id, !t.kept), _read),
          child: Text(t.kept ? l.filesUnkeep : l.filesKeep),
        ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.trash2),
          onPressed: () => remove(f),
          child: Text(l.commonDelete),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final data = timeline;
    if (!widget.viewer) {
      return SettingsPage(
        pattern: const Preferences(),
        leading: widget.leading,
        heading: const SettingsHeading.category(SettingsCategory.files),
        error: error,
        retry: retryRead,
        children: [
          TRSettingsForm(
            children: [
              retentionChoice(
                context,
                label: l.filesRetention,
                days: data?.days,
                loading: data == null && busy,
                enabled: data != null && !busy,
                onChanged: changeDays,
              ),
            ],
          ),
          if ((data?.days ?? 0) > 0) AppText.support(l.filesExpiryHint),
        ],
      );
    }
    final items = data?.transfers ?? const <FileTransfer>[];
    final date = DateFormat.yMMMd(l.localeName);
    final today = DateUtils.dateOnly(DateTime.now());
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    String headingFor(DateTime day) => DateUtils.isSameDay(day, today)
        ? l.filesToday
        : DateUtils.isSameDay(day, yesterday)
        ? l.filesYesterday
        : date.format(day);
    return SettingsPage.workspace(
      title: selecting ? l.filesSelected(selected.length) : l.settingsFiles,
      tools: selecting
          ? null
          : BrowseTools(
              controller: search,
              placeholder: l.filesSearch,
              changed: updateQuery,
              searching: searching,
              toggle: () => setState(() => searching = !searching),
              filter: filterButton(),
              view: viewMenu(l, !busy && items.isNotEmpty),
            ),
      leading: widget.leading,
      pattern: Workspace(
        selecting
            ? [
                TRPaneAction(
                  label: l.filesKeep,
                  loading: _bulkDelete == false,
                  icon: LucideIcons.pin,
                  onPressed: busy || !selected.values.any((t) => !t.kept) ? null : () => bulk(delete: false),
                ),
                TRPaneAction(
                  label: l.commonDelete,
                  icon: LucideIcons.trash2,
                  intent: AppAction.destructive,
                  loading: _bulkDelete == true,
                  onPressed: busy || selected.isEmpty ? null : () => bulk(delete: true),
                ),
                TRPaneAction(
                  label: l.commonCancel,
                  icon: LucideIcons.x,
                  onPressed: busy ? null : () => setState(clearSelection),
                ),
              ]
            : const [],
      ),
      viewport: LayoutBuilder(
        builder: (context, box) {
          final layout = FileTimelineLayout(
            box.maxWidth,
            grid: grid,
            density: density,
            overlay: searching && !selecting ? 0 : TRFloatingPane.topInsetOf(context),
          );
          final columns = layout.columns;
          // A single lazy delegate across dates: a sliver per day would eagerly
          // lay out the first thumbnail of every day, even far offscreen.
          rows.update(items, columns);
          Widget centered(Widget child) => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: pageMaxWidth),
              child: child,
            ),
          );
          Widget buildRow(int index) {
            if (index == 0) {
              return centered(
                AbsorbPointer(
                  absorbing: busy && selecting,
                  child: controls(data, data?.matches ?? items.length, columns),
                ),
              );
            }
            if (index > rows.length) {
              return centered(
                TRButton(
                  onPressed: busy || appending ? null : more,
                  loading: appending,
                  child: Text(appendFailed ? l.routerRetry : l.commonLoadMore),
                ),
              );
            }
            final row = rows[index - 1];
            final content = grid
                ? tiles(
                    columns,
                    (i) =>
                        i + row.start < row.end ? selectable(items[i + row.start]) : const SizedBox.shrink(),
                  )
                : selectable(items[row.start]);
            final heading = row.date == null ? null : headingFor(row.date!);
            final firstHeading = index == 1 && filters.isEmpty && query.isEmpty && error == null;
            return centered(
              Padding(
                padding: firstHeading
                    ? EdgeInsets.zero
                    : heading == null
                    ? layout.rowInset
                    : FileTimelineLayout.headingInset,
                child: heading == null
                    ? content
                    : TRNavigationSection(
                        label: Semantics(header: true, child: Text(heading)),
                        child: content,
                      ),
              ),
            );
          }

          // Split the same lazy timeline at the focal row. The reverse sliver
          // grows upward from it, so no scroll-height estimates are needed.
          final target = anchorFile;
          final split = target == null ? 0 : 1 + rows.rowOf(target);
          const center = ValueKey('files-center');
          final list = GestureDetector(
            key: viewportKey,
            onScaleStart: (_) => pinched = false,
            onScaleUpdate: (details) {
              if (!grid || pinched || details.pointerCount < 2 || busy) return;
              final step = details.scale > 1.22
                  ? 1
                  : details.scale < .82
                  ? -1
                  : 0;
              if (step == 0) return;
              pinched = true;
              resize(
                FileGridDensity.values[(density.index + step).clamp(0, FileGridDensity.values.length - 1)],
                details.localFocalPoint,
              );
            },
            child: CustomScrollView(
              key: ValueKey((target?.transferId ?? target, density)),
              controller: scroll,
              center: center,
              anchor: split == 0 ? 0 : anchor,
              slivers: [
                if (split > 0)
                  SliverPadding(
                    padding: layout.beforeAnchor,
                    sliver: SliverList.builder(
                      itemCount: split,
                      itemBuilder: (_, i) => buildRow(split - i - 1),
                    ),
                  ),
                SliverPadding(
                  key: center,
                  padding: split == 0 ? layout.padding : layout.afterAnchor,
                  sliver: SliverList.builder(
                    itemCount: rows.length + 1 - split + (data?.nextCursor == null ? 0 : 1),
                    itemBuilder: (_, i) => buildRow(split + i),
                  ),
                ),
              ],
            ),
          );
          return CollectionContinuation(controller: scroll, next: appendFailed ? null : more, child: list);
        },
      ),
    );
  }

  Widget tiles(int columns, Widget Function(int) build) => Row(
    spacing: FileTimelineLayout.gutter,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [for (var i = 0; i < columns; i++) Expanded(child: build(i))],
  );

  Widget controls(FileTimeline? data, int matches, int columns) {
    final l = context.l10n;
    return TRFlowColumn.sections(
      children: [
        if (error case final message?) SettingsErrorState(message, retry: retryRead),
        if (filters.isNotEmpty)
          TRActionGroup(
            children: [
              for (final f in filters)
                TRButton(
                  uiSize: UnumSize.secondary(context),
                  appearance: AppAction.alternative,
                  leading: const Icon(LucideIcons.x),
                  onPressed: () => updateFilters({...filters}..remove(f)),
                  child: Text(f.label(l)),
                ),
              TRButton(
                uiSize: UnumSize.secondary(context),
                appearance: AppAction.auxiliary,
                onPressed: () => updateFilters({}),
                child: Text(l.instructionsReset),
              ),
            ],
          ),
        if (data != null && (filters.isNotEmpty || query.isNotEmpty))
          AppText.support(l.filesResults(matches)),
        if (data == null && busy)
          LoadingRegion(
            child: TRNavigationSection(
              label: Semantics(header: true, child: Text(l.filesAll)),
              child: tiles(
                columns,
                (_) => const _Tile(
                  preview: TRSkeleton(shape: TRSkeletonShape.rectangle),
                  menu: loadingMenu,
                ),
              ),
            ),
          )
        else if (data != null && matches == 0)
          if (filters.isNotEmpty || query.isNotEmpty)
            SettingsEmptyState.clearFilters(
              l.filesNoMatch,
              description: l.instructionsReset,
              clear: () {
                search.clear();
                changeSearch('', {});
              },
            )
          else
            SettingsEmptyState(l.filesNoSharedFilesYet),
      ],
    );
  }
}

class _Tile extends StatelessWidget {
  const _Tile({
    required this.preview,
    required this.menu,
    this.transfer,
    this.selected,
    this.name,
    this.caption,
    this.details,
    this.status,
    this.open,
  });
  final FileTransfer? transfer;
  final bool? selected;
  final Widget preview, menu;
  final String? name, caption, details;
  final IconData? status;
  final VoidCallback? open;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    const radius = BorderRadius.all(TRRadii.large);
    final menuSize = TRControlMetrics.heightOf(TRUiDensityScope.resolveSize(context, null));
    return Stack(
      children: [
        FocusableActionDetector(
          enabled: open != null,
          mouseCursor: open == null ? SystemMouseCursors.basic : SystemMouseCursors.click,
          actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) => open?.call())},
          child: Builder(
            builder: (context) => TRFocusRing(
              focused: Focus.of(context).hasFocus,
              child: Semantics(
                button: true,
                selected: selected,
                label: name,
                value: details,
                enabled: open != null,
                child: TRPressTarget(
                  onTap: open,
                  child: ExcludeSemantics(
                    child: TRFlowColumn.related(
                      children: [
                        AspectRatio(
                          aspectRatio: 1,
                          child: DecoratedBox(
                            position: DecorationPosition.foreground,
                            decoration: BoxDecoration(
                              border: Border.all(color: selected == true ? colors.text : colors.border),
                              borderRadius: radius,
                            ),
                            child: ClipRRect(
                              borderRadius: radius,
                              child: ColoredBox(color: colors.surfaceMuted, child: preview),
                            ),
                          ),
                        ),
                        Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  if (name case final text?)
                                    AppText.label(text, truncate: true)
                                  else
                                    const LoadingLine(.8),
                                  if (caption case final text?)
                                    Row(
                                      spacing: TRLayoutGap.caption,
                                      children: [
                                        if (status case final icon?)
                                          Icon(icon, size: TRVisualSize.sm.iconSize, color: colors.textMuted),
                                        Expanded(child: AppText.caption(text, truncate: true)),
                                      ],
                                    )
                                  else
                                    const LoadingLine(.5),
                                ],
                              ),
                            ),
                            SizedBox.square(dimension: menuSize),
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
        PositionedDirectional(bottom: 0, end: 0, child: menu),
      ],
    );
  }
}
