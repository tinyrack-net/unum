import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../session.dart';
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
      final list = await api.sharedFiles();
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
          title: Text('$action $name?'),
          description: const Text('This changes the shared file for all chats.'),
          actions: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => Navigator.pop(c, false),
              child: const Text('Cancel'),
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
      throw const ApiException(0, 'The file must be 128 MiB or smaller.');
    }
    if (!mounted || (names!.contains(file.name) && !await confirm('Replace', file.name))) return;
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
      title: const Text('Files'),
      contentMaxWidth: pageMaxWidth,
      actions: [
        TRIconButton(
          label: 'Refresh files',
          icon: const Icon(LucideIcons.refreshCw),
          onPressed: busy ? null : () => refresh(),
        ),
        TRButton(
          intent: TRIntent.primary,
          onPressed: busy || names == null ? null : () => refresh(upload),
          child: const Text('Upload'),
        ),
      ],
    ),
    children: [
      if (error != null) ErrorAlert(error!),
      Section(
        title: 'Shared files',
        description: 'Available to the assistant with your approval. Up to 128 MiB per file.',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (busy) const Center(child: TRSpinner()),
            if (names?.isEmpty ?? false) const Text('No shared files yet.'),
            for (final name in names ?? <String>[])
              TRNavigationRow(
                label: Text(name),
                leading: const Icon(LucideIcons.download),
                disclosure: false,
                onPressed: () => refresh(() => download(name)),
                trailing: TRIconButton(
                  label: 'Delete $name',
                  icon: const Icon(LucideIcons.trash2),
                  onPressed: () => refresh(() async {
                    if (await confirm('Delete', name)) await api.deleteFile(name);
                  }),
                ),
              ),
          ],
        ),
      ),
    ],
  );
}
