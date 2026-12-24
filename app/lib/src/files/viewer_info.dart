import '../action_roles.dart';

import 'dart:async';

import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import 'file_conversation.dart';
import 'preview.dart';
import 'source.dart';

/// Resolve the same MemoryImage as the viewer, including on web. Listen for
/// only one frame and release our handle, even when the image is animated.
Future<String?> _dimensions(Preview preview) {
  final result = Completer<String?>();
  final stream = MemoryImage(preview.data).resolve(ImageConfiguration.empty);
  late final ImageStreamListener listener;
  listener = ImageStreamListener(
    (info, _) {
      stream.removeListener(listener);
      result.complete('${info.image.width} × ${info.image.height} px');
      info.dispose();
    },
    onError: (_, _) {
      stream.removeListener(listener);
      result.complete(null);
    },
  );
  stream.addListener(listener);
  return result.future;
}

/// Metadata remains available if loading fails. Never read the source again
/// or mistake a partial preview's length for the size of the original.
Future<bool> showViewerInfo(
  BuildContext context,
  FileSource file,
  Future<Preview> future, {
  required bool canOpen,
}) async {
  final l = context.l10n;
  final details = future.then(
    (preview) async => (
      size: file.size ?? preview.original?.length,
      pixels: preview.kind == FileKind.image ? await _dimensions(preview) : null,
    ),
    onError: (_, _) => (size: file.size, pixels: null as String?),
  );
  final attachment = file.attachmentInfo;
  final observer = attachment?.api.config.chatObserver;
  final session = observer is AppSession ? observer : null;
  final linked = GoRouter.maybeOf(context) != null;
  FileTransfer? selected;
  // Start at most one authenticated read per opening, independent of preview
  // decoding. Gallery entries already carry their exact transfer metadata.
  final lookup = attachment == null || attachment.transfer != null || attachment.file.removal != null
      ? null
      : _lookup(attachment.api, attachment.file.id, session);
  final content = FutureBuilder(
    future: details,
    builder: (context, snapshot) {
      final type = [
        if (file.name.contains('.') && file.extension.isNotEmpty) file.extension.toUpperCase(),
        if (file.mime?.isNotEmpty == true) file.mime,
      ].join(' · ');
      final size = file.size ?? snapshot.data?.size;
      return TRListCard(
        children: [
          TRNavigationRow.staticContent(leading: const Icon(LucideIcons.file), label: Text(file.name)),
          if (type.isNotEmpty)
            TRNavigationRow.staticContent(leading: const Icon(LucideIcons.fileType), label: Text(type)),
          if (size != null)
            TRNavigationRow.staticContent(
              leading: const Icon(LucideIcons.hardDrive),
              label: Text(byteLabel(size)),
            ),
          if (snapshot.data?.pixels case final pixels?)
            TRNavigationRow.staticContent(leading: const Icon(LucideIcons.ratio), label: Text(pixels)),
          if (attachment != null)
            FutureBuilder<FileTransfer?>(
              future: lookup,
              initialData: attachment.transfer,
              builder: (c, result) {
                final transfer = result.data;
                if (transfer == null) {
                  final status = switch (attachment.file.removal) {
                    'expired' => l.filesExpired,
                    null => l.commonUnavailable,
                    _ => l.filesRemoved,
                  };
                  return TRNavigationRow.staticContent(
                    leading: const Icon(LucideIcons.messageSquare),
                    label: result.connectionState == ConnectionState.waiting
                        ? const LoadingLine(.5)
                        : Text(status),
                  );
                }
                final title = transfer.title;
                final label = Text(
                  title == null
                      ? l.filesDeletedChat
                      : title.trim().isEmpty
                      ? l.chatNewConversation
                      : title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                );
                final expiry = transfer.expiresAt;
                final retention = Text(
                  transfer.kept
                      ? l.filesKeep
                      : expiry == null
                      ? '${l.filesRetention} · ${l.filesForever}'
                      : l.filesExpires(DateFormat.yMMMd(l.localeName).add_jm().format(expiry)),
                );
                const icon = Icon(LucideIcons.messageSquare);
                if (title == null || !linked) {
                  return TRNavigationRow.staticContent(leading: icon, label: label, description: retention);
                }
                return TRNavigationRow(
                  leading: icon,
                  label: label,
                  description: retention,
                  onPressed: () {
                    selected = transfer;
                    Navigator.pop(c, false);
                  },
                );
              },
            ),
        ],
      );
    },
  );
  Widget actions(BuildContext c) => TRActionGroup(
    alignment: WrapAlignment.end,
    children: [
      if (canOpen)
        TRButton(
          leading: const Icon(LucideIcons.externalLink),
          onPressed: () => Navigator.pop(c, true),
          child: Text(l.viewerOpen),
        ),
      TRButton(
        appearance: AppAction.alternative,
        onPressed: () => Navigator.pop(c),
        child: Text(l.windowClose),
      ),
    ],
  );
  final title = Text(l.viewerFileInfo);
  final compact =
      TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) == TRAdaptiveWidthClass.compact;
  final open = compact
      ? await showTRDrawer<bool>(
          context: context,
          builder: (c) => TRDrawer(title: title, content: content, actions: actions(c)),
        )
      : await showTRDialog<bool>(
          context: context,
          builder: (c) => TRDialog(title: title, content: content, actions: actions(c)),
        );
  if (context.mounted && selected != null) {
    await openFileConversation(context, session, selected!, fromViewer: true);
  }
  return open ?? false;
}

Future<FileTransfer?> _lookup(CoreApi api, String id, AppSession? session) async {
  try {
    if (session != null && !identical(api, session.api)) return null;
    final timeline = session == null
        ? await api.fileTimeline()
        : await session.queries.fetch(Queries.fileTimeline);
    // Resends are newest-first; use the original transfer, not a matching name.
    return timeline.transfers.reversed.where((t) => t.file.id == id).firstOrNull;
  } on Exception {
    // A missing transfer or a failed metadata read must not hide local details.
    return null;
  }
}
