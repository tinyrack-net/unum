import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../files/viewer.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../widgets.dart';
import '../router.dart';

import 'package:go_router/go_router.dart';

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
  const FilesSettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<FilesSettings> createState() => _FilesState();
}

class _FilesState extends State<FilesSettings> {
  CoreApi get api => widget.session.api;
  FileTimeline? timeline;
  Set<_Filter> filters = {};
  final search = TextEditingController();
  final popup = TRPopoverController();
  @override
  void dispose() {
    search.dispose();
    popup.dispose();
    super.dispose();
  }

  void updateFilters(Set<_Filter> value) => setState(() {
    filters = value;
    limit = 50;
  });
  void updateQuery(String value) => setState(() {
    query = value.trim().toLowerCase();
    limit = 50;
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

  Future<void> settings(FileTimeline data) async {
    final l = context.l10n;
    var days = data.days;
    final value = await showTRDialog<int>(
      context: context,
      builder: (c) => StatefulBuilder(
        builder: (ctx, change) => TRDialog(
          title: Text(l.filesSettings),
          description: Text(l.filesTotal(data.count, _bytes(data.bytes))),
          content: TRSettingsForm(
            children: [
              TRSelect<int>.controlled(
                presentation: TRSelectPresentation.adaptive(ctx),
                label: l.filesRetention,
                value: days,
                items: [
                  for (final d in [0, 7, 30, 90, 180, 365]) TRSelectItem(value: d, label: durationLabel(d)),
                ],
                onValueChange: (v) => change(() => days = v ?? days),
              ),
              TRText(l.filesRetentionHelp, color: TRTextColor.muted, variant: TRTextVariant.bodySm),
            ],
          ),
          actions: Wrap(
            alignment: WrapAlignment.end,
            runSpacing: TRSpacing.small,
            spacing: TRSpacing.small,
            children: [
              TRButton(
                appearance: TRAppearance.ghost,
                onPressed: () => Navigator.pop(c),
                child: Text(l.commonCancel),
              ),
              TRButton(
                intent: TRIntent.primary,
                onPressed: days == data.days ? null : () => Navigator.pop(c, days),
                child: Text(l.commonSave),
              ),
            ],
          ),
        ),
      ),
    );
    if (mounted) await changeDays(value);
  }

  String query = "";
  int limit = 50;
  String? error;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    timeline = widget.session.queries.peek(Queries.fileTimeline);

    refresh();
  }

  Future<void> refresh([Future<void> Function()? action]) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      await action?.call();
      final list = await widget.session.queries.fetch(Queries.fileTimeline);
      if (mounted) setState(() => timeline = list);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => error = e.message);
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<bool> confirm(String title, String body, String action) async =>
      await showTRAlertDialog<bool>(
        context: context,
        builder: (c) => TRAlertDialog(
          title: Text(title),
          description: Text(body),
          actions: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => Navigator.pop(c, false),
              child: Text(context.l10n.commonCancel),
            ),
            TRButton(intent: TRIntent.danger, onPressed: () => Navigator.pop(c, true), child: Text(action)),
          ],
        ),
      ) ??
      false;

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

  TRNavigationRow row(FileTransfer t) {
    final l = context.l10n;
    final f = t.file;
    final expires = t.expiresAt;
    final details = [
      t.received ? '↓ ${l.filesReceived}' : '↑ ${l.filesSent}',
      _bytes(f.size),
      DateFormat.jm(l.localeName).format(t.sentAt),
    ].join(' · ');
    final source = [
      if (t.kept) l.filesKeep,
      if (expires != null && _expiresSoon(t)) l.filesExpires(DateFormat.yMd(l.localeName).format(expires)),
      t.title ?? l.filesDeletedChat,
    ].join(' · ');
    return TRNavigationRow(
      disclosure: false,
      leading: Icon(_Filter.format(f).icon),
      label: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      description: Text('$details\n$source', maxLines: 2, overflow: TextOverflow.ellipsis),
      onPressed: busy ? null : () => viewFile(context, FileSource.attachment(api, f)),
      trailing: TRMenu.icon(
        icon: const Icon(LucideIcons.ellipsis),
        label: l.commonOptions(f.name),
        menuChildren: [
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.download),
            onPressed: widget.session.isDemo
                ? null
                : () => exportFile(context, FileSource.attachment(api, f)),
            child: Text(l.chatDownload),
          ),
          if (t.title != null)
            TRMenuItem(
              leadingIcon: const Icon(LucideIcons.messageSquare),
              onPressed: () => context.go(Routes.conversation(t.conversation)),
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
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final data = timeline;
    final groups = <String, List<FileTransfer>>{};
    final date = DateFormat.yMMMd(l.localeName);
    final today = DateUtils.dateOnly(DateTime.now());
    final yesterday = DateTime(today.year, today.month, today.day - 1);
    final formats = filters.intersection(_Filter.formats.toSet());
    var matches = 0;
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
      if (++matches > limit) continue;
      final day = DateUtils.isSameDay(t.sentAt, today)
          ? l.filesToday
          : DateUtils.isSameDay(t.sentAt, yesterday)
          ? l.filesYesterday
          : date.format(t.sentAt);
      (groups[day] ??= []).add(t);
    }
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(l.settingsFiles),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          TRPaneAction(
            iconOnly: true,
            label: l.filesRefreshFiles,
            icon: LucideIcons.refreshCw,
            onPressed: busy ? null : () => refresh(),
          ),
          TRPaneAction(
            iconOnly: true,
            label: l.filesSettings,
            icon: LucideIcons.settings,
            onPressed: busy || data == null ? null : () => settings(data),
          ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        TRSettingsForm(
          children: [
            if (data != null)
              TRNavigationRow(
                label: Text(l.filesTotal(data.count, _bytes(data.bytes))),
                description: Text('${l.filesRetention} · ${durationLabel(data.days)}'),
                onPressed: busy ? null : () => settings(data),
              )
            else if (busy)
              TRNavigationRow.staticContent(label: Text(l.filesAll), description: const LoadingLine(.4))
            else
              TRNavigationRow(label: Text(l.routerRetry), onPressed: refresh, disclosure: false),
            Row(
              spacing: TRSpacing.small,
              children: [
                Expanded(
                  child: TRTextField(
                    controller: search,
                    placeholder: l.filesSearch,
                    leadingIcon: LucideIcons.search,
                    onChanged: updateQuery,
                    trailingAction: search.text.isEmpty
                        ? null
                        : TRFieldAction(
                            label: l.filesClear,
                            icon: LucideIcons.x,
                            onPressed: () {
                              search.clear();
                              updateQuery('');
                            },
                          ),
                  ),
                ),
                filterButton(),
              ],
            ),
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
          ],
        ),
        if (data == null && busy)
          LoadingRegion(
            child: TRNavigationSection(
              label: Semantics(header: true, child: Text(l.filesAll)),
              child: TRSettingsGroup(
                children: [
                  for (final width in [.58, .38, .69])
                    TRNavigationRow(
                      leading: const Icon(LucideIcons.arrowDownLeft),
                      label: LoadingLine(width),
                      description: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [LoadingLine(1 - width / 2), LoadingLine(width)],
                      ),
                      trailing: loadingMenu,
                    ),
                ],
              ),
            ),
          )
        else if (data != null && groups.isEmpty)
          TRSettingsGroup(
            children: [
              if (filters.isNotEmpty || query.isNotEmpty)
                TRNavigationRow(
                  label: Text(l.filesNoMatch),
                  description: Text(l.instructionsReset),
                  onPressed: () {
                    search.clear();
                    updateQuery("");
                    updateFilters({});
                  },
                )
              else
                TRNavigationRow.staticContent(label: Text(l.filesNoSharedFilesYet)),
            ],
          ),
        for (final group in groups.entries)
          TRNavigationSection(
            label: Semantics(header: true, child: Text(group.key)),
            child: TRSettingsGroup(children: group.value.map(row).toList()),
          ),
        if (matches > limit)
          TRButton(onPressed: () => setState(() => limit += 50), child: Text(l.commonLoadMore)),
      ],
    );
  }
}
