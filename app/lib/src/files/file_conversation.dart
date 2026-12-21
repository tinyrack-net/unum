import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../pages/archive_page.dart';
import '../router.dart';
import '../session.dart';

/// Use the same paged-sidebar and archive resolution from the menu and viewer.
Future<void> openFileConversation(
  BuildContext context,
  AppSession? session,
  FileTransfer transfer, {
  bool fromViewer = false,
}) async {
  final title = transfer.title;
  if (title == null) return;
  final router = GoRouter.maybeOf(context);
  final root = Navigator.of(context, rootNavigator: true);
  final active = session == null ? true : await _active(context, session, transfer.conversation);
  if (!context.mounted || active == null || ModalRoute.isCurrentOf(context) == false) return;
  // A compact viewer is a page; the wide chat panel consumes the same back
  // action via PopScope. Never pop the underlying chat or settings route.
  if (fromViewer) await Navigator.of(context).maybePop();
  if (!root.mounted) return;
  if (!active) {
    await root.push(
      MaterialPageRoute<void>(
        builder: (_) => ArchiveViewer(session: session, id: transfer.conversation, title: title),
      ),
    );
  } else {
    router?.go(Routes.conversation(transfer.conversation));
  }
}

Future<bool?> _active(BuildContext context, AppSession session, String id) async {
  try {
    return await session.ensureConversation(id);
  } on ApiException catch (e) {
    if (context.mounted) TRToast.show(context, message: e.message, variant: TRStatusVariant.danger);
  } on Exception {
    if (context.mounted) {
      TRToast.show(context, message: context.l10n.commonUnavailable, variant: TRStatusVariant.danger);
    }
  }
  return null;
}
