import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../files/file_conversation.dart';
import '../files/thumbnail.dart';
import '../files/viewer.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../widgets.dart' show pageMaxWidth;
import 'settings_page.dart' show SettingsCategory;

enum _Density {
  small,
  medium,
  large;

  String label(AppLocalizations l) => switch (this) {
    small => l.filesSmall,
    medium => l.filesMedium,
    large => l.filesLarge,
  };

  int columns(double width) {
    final normal = ((width + TRSpacing.medium) ~/ (TRMeasurements.measureSm + TRSpacing.medium)).clamp(1, 8);
    return switch (this) {
      small => normal + (normal + 1) ~/ 2,
      medium => normal,
      large => (normal * 2 ~/ 3).clamp(1, normal),
    };
  }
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

class _FilterPanel extends StatefulWidget {
  const _FilterPanel(this.initial, this.apply);
  final Set<_Filter> initial;
  final ValueChanged<Set<_Filter>> apply;
  @override
  State<_FilterPanel> createState() => _FilterPanelState();
}

class _FilterPanelState extends State<_FilterPanel> {
  late final draft = {...widget.initial};
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    Widget group(String label, List<_Filter> options, {bool exclusive = false}) => Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: TRSpacing.small,
      children: [
        TRText(label, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
        Wrap(
          spacing: TRSpacing.small,
          runSpacing: TRSpacing.small,
          children: [
            for (final f in options)
              TRToggle(
                pressed: draft.contains(f),
                onPressedChange: (on) => setState(() {
                  if (exclusive) draft.removeAll(options);
                  if (on) {
                    draft.add(f);
                  } else {
                    draft.remove(f);
                  }
                }),
                child: Text(f.label(l)),
              ),
          ],
        ),
      ],
    );
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.large,
      children: [
        group(l.filesDirection, [_Filter.received, _Filter.sent], exclusive: true),
        group(l.filesType, _Filter.formats),
        group(l.filesRetentionStatus, [_Filter.kept, _Filter.soon], exclusive: true),
        group(l.filesStatus, [_Filter.deleted]),
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => setState(draft.clear),
              child: Text(l.instructionsReset),
            ),
            TRButton(
              intent: TRIntent.primary,
              onPressed: () => widget.apply({...draft}),
              child: Text(l.commonApply),
            ),
          ],
        ),
      ],
    );
  }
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

class _FilesState extends State<FilesSettings> with SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  CoreApi get api => widget.session.api;
  FileTimeline? timeline;
  Set<_Filter> filters = {};
  final search = TextEditingController();
  final popup = TRPopoverController();
  @override
  void dispose() {
    scroll.dispose();
    search.dispose();
    popup.dispose();
    super.dispose();
  }

  void updateFilters(Set<_Filter> value) => setState(() {
    resetPosition();
    clearSelection();
    filters = value;
  });
  void updateQuery(String value) => setState(() {
    resetPosition();
    clearSelection();
    query = value.trim().toLowerCase();
  });

  Widget filterButton() {
    final l = context.l10n;
    Widget trigger(VoidCallback open) => filters.isEmpty
        ? TRIconButton(label: l.filesFilters, icon: const Icon(LucideIcons.listFilter), onPressed: open)
        : TRButton(
            leading: const Icon(LucideIcons.listFilter),
            intent: TRIntent.primary,
            onPressed: open,
            child: Text(filters.length.toString(), semanticsLabel: '${l.filesFilters} ${filters.length}'),
          );
    if (MediaQuery.sizeOf(context).width < TRBreakpoints.compact) {
      return trigger(() async {
        FocusScope.of(context).unfocus();
        final result = await showTRDrawer<Set<_Filter>>(
          context: context,
          builder: (c) => TRDrawer(
            title: Text(l.filesFilters),
            content: _FilterPanel(filters, (v) => Navigator.pop(c, v)),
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
      content: _FilterPanel(filters, (v) {
        popup.close();
        updateFilters(v);
      }),
    );
  }

  String durationLabel(int days) {
    final l = context.l10n;
    return days == 0
        ? l.filesForever
        : days == 365
        ? l.filesYear
        : l.filesDays(days);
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
    await run(() async {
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
      final issues = <String>[];
      if (failed.isNotEmpty) {
        final names = failed.take(3).join(', ');
        issues.add(l.filesBulkError(failed.length, failed.length > 3 ? '$names…' : names, targets.length));
      }
      try {
        timeline = await widget.session.queries.fetch(Queries.fileTimeline);
      } on Exception catch (e) {
        if (e is ApiException && e.unauthorized) rethrow;
        issues.add(e.toString());
      }
      if (issues.isNotEmpty) {
        error = issues.join('\n');
        if (mounted) resetPosition();
      }
    });
  }

  final scroll = ScrollController(keepScrollOffset: false);
  final viewportKey = GlobalKey();
  bool pinched = false;
  _Density density = _Density.medium;
  FileTransfer? anchorFile;
  double anchor = 0;
  void resetPosition() {
    anchorFile = null;
    anchor = 0;
    if (scroll.hasClients) scroll.jumpTo(0);
  }

  void resize(_Density next, [Offset? focal]) {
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
          fraction = ((top.dy - TRSpacing.medium) / viewport.size.height).clamp(0.0, 1.0);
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

  Widget densityMenu(AppLocalizations l) => TRMenu.icon(
    label: l.filesDensity,
    uiSize: TRUiSize.md,
    icon: const Icon(LucideIcons.grid3x3),
    menuChildren: [
      TRMenuGroupLabel(child: Text(l.filesDensity)),
      for (final d in _Density.values)
        TRMenuRadioItem<_Density>(
          groupValue: density,
          value: d,
          closeOnActivate: true,
          onChanged: (_) => resize(d),
          child: Text(d.label(l)),
        ),
    ],
  );

  // Keep thumbnail identity stable across search, filter and layout changes.
  final sources = Expando<FileSource>();
  FileSource source(FileTransfer t) => sources[t] ??= FileSource.attachment(api, t.file, transfer: t);

  @override
  void initState() {
    super.initState();
    timeline = widget.session.queries.peek(Queries.fileTimeline);
    watchResources(widget.session, {'files'}, () async {
      if (busy) throw const RetryResource();
      await refresh();
      if (error != null) throw const RetryResource();
    });
    refresh();
  }

  Future<void> refresh([Future<void> Function()? action]) => run(() async {
    await action?.call();
    if (!mounted) return;
    final next = await widget.session.queries.fetch(Queries.fileTimeline);
    if (!mounted) return;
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
          .where((t) => t.file.id == old.file.id && t.sentAt == old.sentAt)
          .firstOrNull;
    }
  });
  Future<bool> confirm(String title, String body, String action) =>
      confirmSettingsDanger(context, title: title, description: body, action: action);

  Future<void> changeDays(int? days) async {
    if (days == null || days == timeline?.days) return;
    final l = context.l10n;
    if (days != 0 && !await confirm(l.filesRetention, l.filesRetentionWarning, l.commonApply)) return;
    if (mounted) await refresh(() => api.setRetention(days));
  }

  Future<void> remove(ChatAttachment file) async {
    final l = context.l10n;
    if (await confirm(
          l.filesConfirmAction(l.commonDelete, file.name),
          l.filesThisChangesTheSharedFileForAll,
          l.commonDelete,
        ) &&
        mounted) {
      await refresh(() => api.deleteFile(file.id));
    }
  }

  Widget selectable(FileTransfer t, List<FileSource> gallery) =>
      GestureDetector(onLongPress: busy || selecting ? null : () => toggle(t), child: item(t, gallery));

  Widget item(FileTransfer t, List<FileSource> gallery) {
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
        viewFile(context, file, gallery: gallery);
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
          leadingIcon: const Icon(LucideIcons.download),
          onPressed: widget.session.isDemo ? null : () => exportFile(context, source(t)),
          child: Text(l.chatDownload),
        ),
        if (t.title != null)
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.messageSquare),
            onPressed: () => openFileConversation(context, widget.session, t),
            child: Text(t.title!, maxLines: 1, overflow: TextOverflow.ellipsis),
          ),
        TRMenuItem(
          leadingIcon: const Icon(LucideIcons.pin),
          onPressed: () => refresh(() => api.keepFile(f.id, !t.kept)),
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
        pattern: Workspace([viewerSearchAction(context, l.filesSearchTitle, SettingsCategory.files)]),
        leading: widget.leading,
        heading: const SettingsHeading.category(SettingsCategory.files),
        error: error,
        retry: refresh,
        children: [
          TRSettingsForm(
            children: [
              TRSelect<int>.controlled(
                presentation: TRSelectPresentation.adaptive(context),
                label: l.filesRetention,
                helperText: l.filesRetentionHelp,
                value: data?.days,
                enabled: data != null && !busy,
                items: [
                  for (final d in [0, 7, 30, 90, 180, 365]) TRSelectItem(value: d, label: durationLabel(d)),
                ],
                onValueChange: changeDays,
              ),
            ],
          ),
          viewerLink(
            context,
            l.manageFiles,
            SettingsCategory.files,
            description: data == null
                ? (busy ? const LoadingLine(.4) : null)
                : Text(l.filesTotal(data.count, _bytes(data.bytes))),
          ),
        ],
      );
    }
    final groups = <String, List<FileTransfer>>{};
    final date = DateFormat.yMMMd(l.localeName);
    final today = DateUtils.dateOnly(DateTime.now());
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    final formats = filters.intersection(_Filter.formats.toSet());

    for (final t in data?.transfers ?? const <FileTransfer>[]) {
      if (filters.contains(t.received ? _Filter.sent : _Filter.received) ||
          filters.contains(_Filter.kept) && !t.kept ||
          filters.contains(_Filter.soon) && !_expiresSoon(t) ||
          filters.contains(_Filter.deleted) && t.title != null ||
          formats.isNotEmpty && !formats.contains(_Filter.format(t.file))) {
        continue;
      }
      if (!t.file.name.toLowerCase().contains(query) &&
          !(t.title ?? l.filesDeletedChat).toLowerCase().contains(query)) {
        continue;
      }
      final day = DateUtils.isSameDay(t.sentAt, today)
          ? l.filesToday
          : DateUtils.isSameDay(t.sentAt, yesterday)
          ? l.filesYesterday
          : date.format(t.sentAt);
      (groups[day] ??= []).add(t);
    }
    final gallery = groups.values.expand((group) => group).map(source).toList(growable: false);
    return SettingsPage.workspace(
      title: selecting
          ? Text(l.filesSelected(selected.length), maxLines: 1, overflow: TextOverflow.ellipsis)
          : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(child: Text(l.manageFiles, maxLines: 1, overflow: TextOverflow.ellipsis)),
                if (grid) densityMenu(l),
              ],
            ),
      leading: widget.leading,
      pattern: Workspace(
        selecting
            ? [
                TRPaneAction(
                  label: l.filesKeep,
                  icon: LucideIcons.pin,
                  onPressed: busy || !selected.values.any((t) => !t.kept) ? null : () => bulk(delete: false),
                ),
                TRPaneAction(
                  label: l.commonDelete,
                  icon: LucideIcons.trash2,
                  intent: TRIntent.danger,
                  onPressed: busy || selected.isEmpty ? null : () => bulk(delete: true),
                ),
                TRPaneAction(
                  label: l.commonCancel,
                  icon: LucideIcons.x,
                  loading: busy,
                  onPressed: busy ? null : () => setState(clearSelection),
                ),
              ]
            : [
                TRPaneAction(
                  iconOnly: true,
                  label: grid ? l.filesListView : l.filesGridView,
                  icon: grid ? LucideIcons.list : LucideIcons.layoutGrid,
                  onPressed: data == null ? null : () => setState(() => grid = !grid),
                ),
                TRPaneAction(
                  iconOnly: true,
                  label: l.filesSelect,
                  icon: LucideIcons.squareCheck,
                  onPressed: busy || gallery.isEmpty ? null : () => setState(() => selecting = true),
                ),
              ],
      ),
      viewport: LayoutBuilder(
        builder: (context, box) {
          final inset = TRPaneHeader.inlineInsetFor(box.maxWidth);
          final width = (box.maxWidth - 2 * inset).clamp(0.0, pageMaxWidth);
          final columns = grid ? density.columns(width) : 1;
          // A single lazy delegate across dates: a sliver per day would eagerly
          // lay out the first thumbnail of every day, even far offscreen.
          final rows = <({String? heading, List<FileTransfer> group, int start})>[
            for (final day in groups.entries)
              for (var i = 0; i < day.value.length; i += columns)
                (heading: i == 0 ? day.key : null, group: day.value, start: i),
          ];
          Widget centered(Widget child) => Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: pageMaxWidth),
              child: child,
            ),
          );
          Widget buildRow(int index) {
            if (index == 0) {
              return centered(
                AbsorbPointer(absorbing: busy && selecting, child: controls(data, gallery.length, columns)),
              );
            }
            final row = rows[index - 1];
            final content = grid
                ? tiles(
                    columns,
                    (i) => i + row.start < row.group.length
                        ? selectable(row.group[i + row.start], gallery)
                        : const SizedBox.shrink(),
                  )
                : selectable(row.group[row.start], gallery);
            final heading = row.heading;
            final firstHeading = index == 1 && filters.isEmpty && query.isEmpty && error == null;
            final gap = heading != null
                ? TRSpacing.large
                : grid
                ? TRSpacing.medium
                : TRSpacing.extraSmall;
            return centered(
              Padding(
                padding: firstHeading ? EdgeInsets.zero : EdgeInsets.only(top: gap),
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
          final split = target == null
              ? 0
              : 1 + rows.indexWhere((r) => r.group.skip(r.start).take(columns).contains(target));
          const center = ValueKey('files-center');
          const top = TRSpacing.large;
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
                _Density.values[(density.index + step).clamp(0, _Density.values.length - 1)],
                details.localFocalPoint,
              );
            },
            child: CustomScrollView(
              key: ValueKey((target, density)),
              controller: scroll,
              center: center,
              anchor: split == 0 ? 0 : anchor,
              slivers: [
                if (split > 0)
                  SliverPadding(
                    padding: EdgeInsets.only(left: inset, right: inset, top: top),
                    sliver: SliverList.builder(
                      itemCount: split,
                      itemBuilder: (_, i) => buildRow(split - i - 1),
                    ),
                  ),
                SliverPadding(
                  key: center,
                  padding: EdgeInsets.only(
                    left: inset,
                    right: inset,
                    bottom: TRSpacing.extraLarge,
                  ).add(split == 0 ? EdgeInsets.only(top: top) : EdgeInsets.zero),
                  sliver: SliverList.builder(
                    itemCount: rows.length + 1 - split,
                    itemBuilder: (_, i) => buildRow(split + i),
                  ),
                ),
              ],
            ),
          );
          return Column(
            children: [
              Padding(
                padding: EdgeInsets.only(
                  left: inset,
                  right: inset,
                  top: TRFloatingPane.topInsetOf(context) + TRSpacing.extraLarge,
                ),
                child: centered(
                  AbsorbPointer(
                    absorbing: busy && selecting,
                    child: Row(
                      spacing: TRSpacing.small,
                      children: [
                        Expanded(
                          child: SettingsSearch.live(
                            controller: search,
                            autofocus: widget.autofocus,
                            placeholder: l.filesSearch,
                            onChanged: updateQuery,
                          ),
                        ),
                        filterButton(),
                      ],
                    ),
                  ),
                ),
              ),
              Expanded(child: list),
            ],
          );
        },
      ),
    );
  }

  Widget tiles(int columns, Widget Function(int) build) => Row(
    spacing: TRSpacing.medium,
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [for (var i = 0; i < columns; i++) Expanded(child: build(i))],
  );

  Widget controls(FileTimeline? data, int matches, int columns) {
    final l = context.l10n;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.large,
      children: [
        if (error case final message?) SettingsErrorState(message, retry: refresh),
        if (filters.isNotEmpty)
          Wrap(
            spacing: TRSpacing.small,
            runSpacing: TRSpacing.small,
            children: [
              for (final f in filters)
                TRButton(
                  uiSize: TRUiSize.sm,
                  appearance: TRAppearance.outline,
                  leading: const Icon(LucideIcons.x),
                  onPressed: () => updateFilters({...filters}..remove(f)),
                  child: Text(f.label(l)),
                ),
              TRButton(
                uiSize: TRUiSize.sm,
                appearance: TRAppearance.ghost,
                onPressed: () => updateFilters({}),
                child: Text(l.instructionsReset),
              ),
            ],
          ),
        if (data != null && (filters.isNotEmpty || query.isNotEmpty))
          TRText(l.filesResults(matches), variant: TRTextVariant.bodySm, color: TRTextColor.muted),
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
            SettingsEmptyState.action(
              l.filesNoMatch,
              description: l.instructionsReset,
              onPressed: () {
                search.clear();
                updateQuery("");
                updateFilters({});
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
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      spacing: TRSpacing.small,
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
                                    TRText(text, variant: TRTextVariant.label, truncate: true)
                                  else
                                    const LoadingLine(.8),
                                  if (caption case final text?)
                                    Row(
                                      spacing: TRSpacing.extraSmall,
                                      children: [
                                        if (status case final icon?)
                                          Icon(
                                            icon,
                                            size: TRControlMetrics.iconSizeOf(TRUiSize.sm),
                                            color: colors.textMuted,
                                          ),
                                        Expanded(
                                          child: TRText(
                                            text,
                                            variant: TRTextVariant.caption,
                                            color: TRTextColor.muted,
                                            truncate: true,
                                          ),
                                        ),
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
