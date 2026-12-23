import '../command_lane.dart';

import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_page.dart';
import '../core_client.dart';
import '../files/viewer.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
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
  int limit = 50;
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
    archive = await widget.session.queries.fetch(_archive);
    pendingReload = false;
  }

  String period(int days) {
    final l = context.l10n;
    return switch (days) {
      0 => l.filesForever,
      365 => l.filesYear,
      _ => l.filesDays(days),
    };
  }

  Future<void> changeDays(int? days) async {
    final data = archive;
    if (data == null || days == null || days == data.days) return;
    final l = context.l10n;
    var count = 0;
    if (days > 0) {
      final cutoff = DateTime.now().millisecondsSinceEpoch ~/ 1000 - days * Duration.secondsPerDay;
      count = data.conversations.where((entry) => entry.archivedAt <= cutoff).length;
      if (!await confirmSettingsDanger(
        context,
        title: l.archiveRetention,
        description: l.archiveRetentionWarning(period(days), count),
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

  String? project(ConversationSummary chat) => widget.session.project(chat.project)?.name;

  TRNavigationRow row(ArchivedConversation entry, int days, DateFormat date) {
    final l = context.l10n;
    final chat = entry.conversation;
    final archived = DateTime.fromMillisecondsSinceEpoch(entry.archivedAt * 1000);
    final details = [
      ?project(chat),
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
    // Project names may arrive after the archive response. Rebuild labels and
    // search matches without fetching the archive on unrelated notifications.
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
              if (data == null && busy)
                TRSelect<int>.loading(
                  label: l.archiveRetention,
                  helperText: l.archiveRetentionHelp,
                  loadingLabel: l.demoLoading,
                )
              else
                TRSelect<int>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  label: l.archiveRetention,
                  helperText: l.archiveRetentionHelp,
                  value: data?.days,
                  enabled: data != null && !locked,
                  items: [
                    for (final d in [0, 7, 30, 90, 180, 365]) TRSelectItem(value: d, label: period(d)),
                  ],
                  onValueChange: changeDays,
                ),
            ],
          ),
          viewerLink(context, l.manageArchive, SettingsCategory.archive),
        ],
      );
    }
    final date = DateFormat.yMd(l.localeName);
    final matches = data?.conversations
        .where((entry) {
          final chat = entry.conversation;
          return query.isEmpty ||
              chat.title.toLowerCase().contains(query) ||
              (project(chat)?.toLowerCase().contains(query) ?? false);
        })
        .take(limit + 1)
        .toList();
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
        changed: (value) => setState(() {
          query = value.trim().toLowerCase();
          limit = 50;
        }),
      ),
      children: [
        if (data == null && busy)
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
        else if (data != null && matches != null) ...[
          if (matches.isEmpty)
            SettingsEmptyState(query.isEmpty ? l.archiveEmpty : l.archiveNoMatch)
          else
            TRSettingsGroup(children: [for (final entry in matches.take(limit)) row(entry, data.days, date)]),
          if (matches.length > limit)
            TRButton(onPressed: () => setState(() => limit += 50), child: Text(l.commonLoadMore)),
        ],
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
  List<TranscriptItem>? items;
  Query<List<TranscriptItem>> get _transcript {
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
              if (snapshot != null && (snapshot.isNotEmpty || error != null)) {
                return ReadOnlyTranscript(
                  key: ObjectKey(snapshot),
                  session: widget.session,
                  items: snapshot,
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
