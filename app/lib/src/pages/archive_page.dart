import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_page.dart';
import '../core_client.dart';
import '../files/viewer.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../session.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsUp;

class ArchiveSettings extends StatefulWidget {
  const ArchiveSettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;

  @override
  State<ArchiveSettings> createState() => _ArchiveSettingsState();
}

class _ArchiveSettingsState extends State<ArchiveSettings> with SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  ArchiveList? archive;
  final search = TextEditingController();
  String query = '';
  int limit = 50;
  bool invalidated = false;

  @override
  void initState() {
    super.initState();
    widget.session.addListener(onSessionChange);
    refresh();
  }

  @override
  void dispose() {
    widget.session.removeListener(onSessionChange);
    search.dispose();
    super.dispose();
  }

  void onSessionChange() {
    if (widget.session.stage != AppStage.ready) return;
    if (busy) {
      invalidated = true;
    } else {
      refresh();
    }
  }

  Future<void> refresh([Future<void> Function()? action]) => run(() async {
    if (action != null) await action();
    if (!mounted) return;
    // Once a mutation succeeds, a failed reload must not leave stale actions enabled.
    if (action != null) archive = null;
    do {
      invalidated = false;
      archive = await widget.session.api.archiveList();
    } while (mounted && invalidated);
  });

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
        title: l.filesRetention,
        description: l.archiveRetentionWarning(period(days), count),
        action: l.commonApply,
      )) {
        return;
      }
    }
    if (mounted) await refresh(() => widget.session.api.setArchiveDays(days, count));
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
      await refresh(() => widget.session.deleteConversation(chat.id));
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
      onPressed: busy
          ? null
          : () => Navigator.of(context, rootNavigator: true).push(
              MaterialPageRoute<void>(
                builder: (_) => ArchiveViewer(session: widget.session, id: chat.id, title: chat.title),
              ),
            ),
      trailing: TRMenu.icon(
        enabled: !busy,
        icon: const Icon(LucideIcons.ellipsis),
        label: l.commonOptions(chat.title),
        menuChildren: [
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.archiveRestore),
            onPressed: () => refresh(() => widget.session.restoreConversation(chat.id)),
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
  Widget build(BuildContext context) {
    final l = context.l10n;
    final data = archive;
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
      pattern: Workspace([
        TRPaneAction(
          iconOnly: true,
          label: l.environmentsRefresh,
          icon: LucideIcons.refreshCw,
          onPressed: busy ? null : () => refresh(),
        ),
      ]),
      leading: widget.leading,
      title: Text(l.archiveTitle),
      error: error,
      retry: refresh,
      children: [
        TRSettingsForm(
          children: [
            TRSelect<int>.controlled(
              presentation: TRSelectPresentation.adaptive(context),
              label: l.filesRetention,
              helperText: l.archiveRetentionHelp,
              value: data?.days,
              enabled: data != null && !busy,
              items: [
                for (final d in [0, 7, 30, 90, 180, 365]) TRSelectItem(value: d, label: period(d)),
              ],
              onValueChange: changeDays,
            ),
            SettingsSearch.live(
              controller: search,
              placeholder: l.archiveSearch,
              onChanged: (value) => setState(() {
                query = value.trim().toLowerCase();
                limit = 50;
              }),
            ),
          ],
        ),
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

class _ArchiveViewerState extends State<ArchiveViewer> with SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  List<TranscriptItem>? items;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load() => run(() async {
    items = await widget.session.api.archivedItems(widget.id);
  });

  @override
  Widget build(BuildContext context) => TRSurface.page(
    child: SafeArea(
      child: FileWorkspace(
        child: TRFloatingPane(
          header: TRPaneHeader(
            leading: const SettingsUp(),
            title: Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis),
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
                  session: widget.session,
                  items: snapshot,
                  leading: error == null ? null : SettingsErrorState(error!),
                );
              }
              return Padding(
                padding: EdgeInsets.only(top: TRFloatingPane.topInsetOf(context)),
                child: switch (items) {
                  null when error != null => Center(
                    child: SingleChildScrollView(child: SettingsErrorState(error!, retry: load)),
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
