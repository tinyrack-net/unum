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

enum _Filter { all, received, sent, kept }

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
  _Filter filter = _Filter.all;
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

  Widget row(FileTransfer t) {
    final l = context.l10n;
    final f = t.file;
    final expires = t.expiresAt;
    final details = [
      t.received ? l.filesReceived : l.filesSent,
      _bytes(f.size),
      DateFormat.jm(l.localeName).format(t.sentAt),
    ].join(' · ');
    final source = [
      if (t.kept) l.filesKeep,
      if (expires != null && expires.difference(DateTime.now()).inDays < 7)
        l.filesExpires(DateFormat.yMd(l.localeName).format(expires)),
      t.title ?? l.filesDeletedChat,
    ].join(' · ');
    return TRNavigationRow(
      disclosure: false,
      leading: Icon(t.received ? LucideIcons.arrowDownLeft : LucideIcons.arrowUpRight),
      label: Text(f.name, maxLines: 1, overflow: TextOverflow.ellipsis),
      description: Text('$details\n$source', maxLines: 2, overflow: TextOverflow.ellipsis),
      onPressed: busy ? null : () => viewFile(context, FileSource.attachment(api, f)),
      trailing: TRMenu.icon(
        icon: const Icon(LucideIcons.ellipsis),
        label: l.commonOptions(f.name),
        menuChildren: [
          TRMenuItem(
            leadingIcon: const Icon(LucideIcons.download),
            onPressed: () => exportFile(context, FileSource.attachment(api, f)),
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
    var matches = 0;
    for (final t in data?.transfers ?? const <FileTransfer>[]) {
      if (!switch (filter) {
        _Filter.all => true,
        _Filter.kept => t.kept,
        _Filter.sent => !t.received,
        _Filter.received => t.received,
      }) {
        continue;
      }
      if (!t.file.name.toLowerCase().contains(query) &&
          !(t.title ?? l.filesDeletedChat).toLowerCase().contains(query)) {
        continue;
      }
      if (++matches > limit) break;
      (groups[date.format(t.sentAt)] ??= []).add(t);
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
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        Section(
          title: data == null ? l.filesAll : l.filesTotal(data.count, _bytes(data.bytes)),
          description: l.filesRetentionHelp,
          child: TRSelect<int>.controlled(
            presentation: TRSelectPresentation.adaptive(context),
            enabled: !busy && data != null,
            label: l.filesRetention,
            value: data?.days ?? 0,
            items: [
              for (final d in [0, 7, 30, 90, 180, 365])
                TRSelectItem(
                  value: d,
                  label: d == 0
                      ? l.filesForever
                      : d == 365
                      ? l.filesYear
                      : l.filesDays(d),
                ),
            ],
            onValueChange: changeDays,
          ),
        ),
        TRTextField(
          label: l.filesSearch,
          onChanged: (v) => setState(() {
            query = v.trim().toLowerCase();
            limit = 50;
          }),
        ),
        TRSelect<_Filter>.controlled(
          presentation: TRSelectPresentation.adaptive(context),
          value: filter,
          items: [
            TRSelectItem(value: _Filter.all, label: l.filesAll),
            TRSelectItem(value: _Filter.received, label: l.filesReceived),
            TRSelectItem(value: _Filter.sent, label: l.filesSent),
            TRSelectItem(value: _Filter.kept, label: l.filesKeep),
          ],
          onValueChange: (v) => setState(() {
            filter = v ?? filter;
            limit = 50;
          }),
        ),
        if (data == null && busy)
          LoadingRegion(
            child: Section.list(
              title: l.filesAll,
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
          )
        else if (data != null && groups.isEmpty)
          TRText(data.transfers.isEmpty ? l.filesNoSharedFilesYet : l.filesNoMatch, color: TRTextColor.muted),
        for (final group in groups.entries)
          Section.list(title: group.key, children: group.value.map(row).toList()),
        if (matches > limit)
          TRButton(onPressed: () => setState(() => limit += 50), child: Text(l.commonLoadMore)),
      ],
    );
  }
}
