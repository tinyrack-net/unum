import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import 'external_stub.dart' if (dart.library.io) 'external_io.dart';
import 'source.dart';

bool get mobileShare =>
    !kIsWeb && [TargetPlatform.android, TargetPlatform.iOS].contains(defaultTargetPlatform);

Future<void> exportFile(
  BuildContext context,
  FileSource file, {
  bool external = false,
  Uint8List? original,
}) async {
  if (!file.canExport) return;
  try {
    final location = external || mobileShare ? null : await getSaveLocation(suggestedName: file.name);
    if (!external && !mobileShare && location == null) return;
    final bytes = original ?? await file.read();
    if (!context.mounted) return;
    if (external) {
      if (!await openCopy(file.name, bytes)) throw StateError('No handler');
      return;
    }
    final data = XFile.fromData(bytes, name: file.name, mimeType: file.mime ?? 'application/octet-stream');
    if (mobileShare) {
      final box = context.findRenderObject()! as RenderBox;
      await SharePlus.instance.share(
        ShareParams(
          files: [data],
          fileNameOverrides: [file.name],
          sharePositionOrigin: box.localToGlobal(Offset.zero) & box.size,
        ),
      );
    } else {
      await data.saveTo(location!.path);
    }
  } catch (_) {
    if (context.mounted) {
      TRToast.show(
        context,
        message: external ? context.l10n.viewerOpenFailed : context.l10n.coreDownloadFailed,
        variant: TRStatusVariant.danger,
      );
    }
  }
}
