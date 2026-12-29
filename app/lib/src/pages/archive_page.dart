import 'dart:async';

import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_page.dart';
import '../command_lane.dart';
import '../core_client.dart';
import '../files/viewer.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import 'settings_page.dart' show SettingsCategory, SettingsUp;

class ArchiveSettings extends StatefulWidget {
  const ArchiveSettings({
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
  State<ArchiveSettings> createState() => _ArchiveSettingsState();
}

class _ArchiveSettingsState extends State<ArchiveSettings>
    with CommandLane, SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  static final _archive = Query((api) => api.archiveList());
  ArchiveList? archive;
  late bool searching = widget.autofocus;
  final search = TextEditingController();
  String query = '';
  Timer? _debounce;
  bool _queued = false;

  void updateQuery(String value) {
    final next = value.trim();
    if (next == query) return;
    _debounce?.cancel();
    setState(() {
      query = next;
      archive = null;
      error = null;
      _queued = false;
    });
    _debounce = Timer(next.isEmpty ? Duration.zero : const Duration(milliseconds: 200), () {
      if (busy) {
        _queued = true;
      } else {
        refresh();
      }
    });
  }

  @override
  void settled() {
    if (_queued) {
      _queued = false;
      scheduleMicrotask(() {
        if (mounted) refresh();
      });
    }
  }

  bool pendingReload = false;
  bool get locked => busy || pendingReload;

  @override
  void initState() {
    super.initState();
    archive = widget.session.queries.peek(_archive);
    watchResources(widget.session, {'conversations', 'projects', 'settings'}, () async {
      if (busy) throw const RetryResource();
      await refresh();
      if (error != null) throw const RetryResource();
    });
    refresh();
  }

  @override
  void dispose() {
    _debounce?.cancel();
    search.dispose();
    super.dispose();
  }

  Future<void> refresh() => runRead(_read);

  Future<void> _write(Future<void> Function() action) => runThenRead(() async {
    await action();
    // Retain the snapshot but prevent stale actions if the reload fails.
    pendingReload = true;
  }, _read);

  Future<void> _read() async {
    if (!mounted) return;
    final requested = query;
    final target = archive?.conversations.length ?? 0;
    var page = requested.isEmpty
        ? await widget.session.queries.fetch(_archive)
        : await widget.session.api.archiveList(query: requested);
    if (!mounted || requested != query) return;
    // Refresh the loaded range atomically: a live change or restore on page
    // two must not clamp the viewport back to the end of the first page.
    final rows = {for (final row in page.conversations) row.conversation.id: row};
    final cursors = <String>{};
    while (rows.length < target && page.nextCursor != null) {
      if (!cursors.add(page.nextCursor!)) throw const FormatException('Repeated archive cursor');
      page = await widget.session.api.archiveList(query: requested, cursor: page.nextCursor);
      if (!mounted || requested != query) return;
      for (final row in page.conversations) {
        rows[row.conversation.id] = row;
      }
    }
    archive = ArchiveList(page.days, rows.values.toList(), page.nextCursor);
    pendingReload = false;
  }

  Future<void> more() async {
    final previous = archive;
    final cursor = previous?.nextCursor;
    if (previous == null || cursor == null || locked || error != null) return;
    await runRead(() async {
      if (!identical(previous, archive)) return;
      final next = await widget.session.api.archiveList(query: query, cursor: cursor);
      if (!mounted || !identical(previous, archive)) return;
      final ids = previous.conversations.map((e) => e.conversation.id).toSet();
      archive = ArchiveList(next.days, [
        ...previous.conversations,
        ...next.conversations.where((e) => ids.add(e.conversation.id)),
      ], next.nextCursor);
    });
  }

  Future<void> changeDays(int? days) async {
    final data = archive;
    if (data == null || days == null || days == data.days) return;
    final l = context.l10n;
    var count = 0;
    if (days > 0) {
      int? preview;
      await run(() async {
        preview = await widget.session.api.archiveCount(days: days);
      });
      if (!mounted || preview == null) return;
      count = preview!;
      if (!await confirmSettingsDanger(
        context,
        title: l.archiveRetention,
        description: l.archiveRetentionWarning(retentionPeriod(l, days), count),
        action: l.commonApply,
      )) {
        return;
      }
    }
    if (mounted) await _write(() => widget.session.api.setArchiveDays(days, count));
  }

  Future<void> remove(ConversationSummary chat) async {
    final l = context.l10n;
    if (await confirmSettingsDanger(
          context,
          title: l.homeDeleteThisConversation,
          description: l.chatDeleteConsequences(chat.title),
          action: l.archiveDelete,
        ) &&
        mounted) {
      await _write(() => widget.session.deleteConversation(chat.id));
    }
  }

  TRNavigationRow row(ArchivedConversation entry, int days, DateFormat date) {
    final l = context.l10n;
    final chat = entry.conversation;
    final archived = DateTime.fromMillisecondsSinceEpoch(entry.archivedAt * 1000);
    final details = [
      ?(entry.projectName ?? widget.session.project(chat.project)?.name),
      l.archiveDate(date.format(archived)),
      if (days > 0) l.filesExpires(date.format(archived.add(Duration(days: days)))),
    ];
    return TRNavigationRow(
      key: ValueKey(chat.id),
      disclosure: false,
      label: Text(chat.title, maxLines: 1, overflow: TextOverflow.ellipsis),
      description: Text(details.join('\n'), maxLines: details.length, overflow: TextOverflow.ellipsis),
      onPressed: locked
          ? null
          : () => Navigator.of(context, rootNavigator: true).push(
              MaterialPageRoute<void>(
                builder: (_) => ArchiveViewer(session: widget.session, id: chat.id, title: chat.title),
              ),
            ),
      trailing: TRMenu.icon(
        enabled: !locked,
        icon: const Icon(LucideIcons.ellipsis),
        label: l.commonOptions(chat.title),
        menuChildren: [
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.archiveRestore),
            onPressed: () => _write(() => widget.session.restoreConversation(chat.id)),
            child: Text(l.archiveRestore),
          ),
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.trash2),
            onPressed: () => remove(chat),
            child: Text(l.archiveDelete),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    // Project names may arrive after the archive response.
    listenable: widget.session,
    builder: (context, _) => buildArchive(context),
  );

  Widget buildArchive(BuildContext context) {
    final l = context.l10n;
    final data = archive;
    if (!widget.viewer) {
      return SettingsPage(
        pattern: Workspace([viewerSearchAction(context, l.archiveSearchTitle, SettingsCategory.archive)]),
        leading: widget.leading,
        heading: const SettingsHeading.category(SettingsCategory.archive),
        error: error,
        retry: retryRead,
        children: [
          TRSettingsForm(
            children: [
              retentionChoice(
                context,
                label: l.archiveRetention,
                days: data?.days,
                loading: data == null && busy,
                enabled: data != null && !locked,
                onChanged: changeDays,
              ),
            ],
          ),
          if ((data?.days ?? 0) > 0) AppText.support(l.archiveExpiryHint),
          viewerLink(context, l.manageArchive, SettingsCategory.archive),
        ],
      );
    }
    final date = DateFormat.yMd(l.localeName);
    final rows = data?.conversations ?? const <ArchivedConversation>[];
    final hasMore = data?.nextCursor != null;
    // Keep group surfaces and dividers, but build only viewport-sized batches.
    const size = 5;
    return SettingsPage(
      pattern: const Workspace([]),
      leading: widget.leading,
      heading: SettingsHeading.secondary(l.manageArchive),
      error: error,
      retry: retryRead,
      tools: BrowseTools(
        controller: search,
        searching: searching,
        toggle: () => setState(() => searching = !searching),
        placeholder: l.archiveSearch,
        changed: updateQuery,
      ),
      next: hasMore && !locked ? more : null,
      collection: rows.isEmpty
          ? null
          : SliverList.separated(
              key: ValueKey(query),
              itemCount: (rows.length + size - 1) ~/ size,
              separatorBuilder: (_, _) => const SizedBox(height: TRLayoutGap.pageGroup),
              itemBuilder: (_, i) => TRSettingsGroup(
                children: [
                  for (final entry in rows.getRange(i * size, ((i + 1) * size).clamp(0, rows.length)))
                    row(entry, data!.days, date),
                ],
              ),
            ),
      children: [
        if (data == null && error == null)
          LoadingRegion(
            child: TRSettingsGroup(
              children: [
                for (final width in [.58, .38, .69])
                  TRNavigationRow.staticContent(
                    label: LoadingLine(width),
                    description: const LoadingLine(.42),
                    trailing: loadingMenu,
                  ),
              ],
            ),
          )
        else if (data != null && rows.isEmpty)
          if (query.isEmpty)
            SettingsEmptyState(l.archiveEmpty)
          else
            SettingsEmptyState.clearFilters(
              l.archiveNoMatch,
              description: l.filesClear,
              clear: () {
                search.clear();
                updateQuery('');
              },
            ),
        if (hasMore && error == null)
          TRButton(onPressed: locked ? null : more, loading: busy, child: Text(l.commonLoadMore)),
      ],
    );
  }
}

/// Standalone read-only route for both settings and shared-file links.
class ArchiveViewer extends StatefulWidget {
  const ArchiveViewer({required this.session, required this.id, required this.title, super.key});
  final AppSession session;
  final String id, title;
  @override
  State<ArchiveViewer> createState() => _ArchiveViewerState();
}

class _ArchiveViewerState extends State<ArchiveViewer> with CommandLane, SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  TranscriptPage? items;
  Query<TranscriptPage> get _transcript {
    final id = widget.id;
    return widget.session.queries.key(('conversations', ('archive', id)), (api) => api.archivedItems(id));
  }

  @override
  void initState() {
    super.initState();
    items = widget.session.queries.peek(_transcript);
    watchResources(widget.session, {'conversations'}, () async {
      if (busy) throw const RetryResource();
      await load();
      if (_transientFailure) throw const RetryResource();
    });
    load();
  }

  bool _transientFailure = false;
  Future<void> load() => runRead(() async {
    _transientFailure = false;
    try {
      items = await widget.session.queries.fetch(_transcript);
    } on ApiException catch (e) {
      _transientFailure = e.connectionFailure || e.status == 429;
      if (e.status == 404) items = null;
      rethrow;
    }
  });

  @override
  Widget build(BuildContext context) => TRSurface.page(
    child: SafeArea(
      child: FileWorkspace(
        child: TRFloatingPane(
          keepTitle: true,
          titleSurface: false,
          header: TRPaneHeader.standard(
            leading: const TRPaneLeading.custom(SettingsUp()),
            title: TRPaneTitle.text(widget.title),
            paneActions: [
              TRPaneAction(
                label: context.l10n.archiveRestore,
                onPressed: busy || items == null
                    ? null
                    : () => run(() async {
                        await widget.session.restoreConversation(widget.id);
                        if (context.mounted) Navigator.of(context).pop();
                      }),
              ),
            ],
          ),
          body: Builder(
            builder: (context) {
              final snapshot = items;
              if (snapshot != null && (snapshot.items.isNotEmpty || error != null)) {
                return ReadOnlyTranscript(
                  key: ObjectKey(snapshot),
                  archiveId: widget.id,
                  session: widget.session,
                  items: snapshot.items,
                  itemStart: snapshot.itemStart,
                  turnStart: snapshot.turnStart,
                  older: (before) => widget.session.api.archivedItems(widget.id, before: before),
                  leading: error == null ? null : SettingsErrorState(error!, retry: retryRead),
                );
              }
              return Padding(
                padding: EdgeInsets.only(top: TRFloatingPane.topInsetOf(context)),
                child: switch (items) {
                  null when error != null => Center(
                    child: SingleChildScrollView(child: SettingsErrorState(error!, retry: retryRead)),
                  ),
                  null => const TranscriptLoading(),
                  _ => Center(child: Text(context.l10n.archiveEmptyTranscript)),
                },
              );
            },
          ),
        ),
      ),
    ),
  );
}
