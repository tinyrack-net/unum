import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';

import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../session.dart';
import '../loading.dart';
import '../core_client.dart';
import '../widgets.dart';

class FilesSettings extends StatefulWidget {
  const FilesSettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<FilesSettings> createState() => _FilesState();
}

class _FilesState extends State<FilesSettings> {
  CoreApi get api => widget.session.api;
  List<String>? names;
  String? error;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    names = widget.session.queries.peek(Queries.sharedFiles);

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
      final list = await widget.session.queries.fetch(Queries.sharedFiles);
      if (mounted) setState(() => names = list);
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

  Future<bool> confirm(String action, String name) async =>
      await showTRAlertDialog<bool>(
        context: context,
        builder: (c) => TRAlertDialog(
          title: Text(context.l10n.filesConfirmAction(action.toString(), name.toString())),
          description: Text(context.l10n.filesThisChangesTheSharedFileForAll),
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
  Future<void> upload() async {
    final file = await openFile();
    if (file == null || !mounted) return;
    if (await file.length() > 128 * 1024 * 1024) {
      throw ApiException(0, currentMessages.filesTheFileMustBeMiBOrSmaller);
    }
    if (!mounted || (names!.contains(file.name) && !await confirm(context.l10n.filesReplace, file.name))) {
      return;
    }
    await api.uploadFile(file.name, await file.readAsBytes());
  }

  Future<void> download(String name) async {
    final location = await getSaveLocation(suggestedName: name);
    if (location == null) return;
    final data = await api.downloadFile(name);
    await XFile.fromData(
      Uint8List.fromList(data),
      name: name,
      mimeType: 'application/octet-stream',
    ).saveTo(location.path);
  }

  @override
  Widget build(BuildContext context) => PageBody(
    header: TRPaneHeader(
      leading: widget.leading,
      title: Text(context.l10n.settingsFiles),
      contentMaxWidth: pageMaxWidth,
      paneActions: [
        TRPaneAction(
          iconOnly: true,
          label: context.l10n.filesRefreshFiles,
          icon: LucideIcons.refreshCw,
          onPressed: busy ? null : () => refresh(),
        ),
        TRPaneAction(
          intent: TRIntent.primary,
          onPressed: busy || names == null ? null : () => refresh(upload),
          icon: LucideIcons.upload,
          label: context.l10n.filesUpload,
        ),
      ],
    ),
    children: [
      if (error != null) ErrorAlert(error!),
      Section(
        title: context.l10n.filesSharedFiles,
        description: context.l10n.filesAvailableToTheAssistantWithYourApproval,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (busy && names == null)
              const LoadingRegion(
                child: LoadingRows(
                  leading: Icon(LucideIcons.download),
                  trailing: LoadingSlot(
                    TRIconButton(label: '', icon: Icon(LucideIcons.trash2), onPressed: null),
                  ),
                ),
              ),
            if (names?.isEmpty ?? false) Text(context.l10n.filesNoSharedFilesYet),
            for (final name in names ?? <String>[])
              TRNavigationRow(
                label: Text(name),
                leading: const Icon(LucideIcons.download),
                disclosure: false,
                onPressed: () => refresh(() => download(name)),
                trailing: TRIconButton(
                  label: context.l10n.filesDelete(name.toString()),
                  icon: const Icon(LucideIcons.trash2),
                  onPressed: () => refresh(() async {
                    if (await confirm(context.l10n.commonDelete, name)) await api.deleteFile(name);
                  }),
                ),
              ),
          ],
        ),
      ),
    ],
  );
}
