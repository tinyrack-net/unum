import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:material_ui/material_ui.dart';
import 'package:share_plus/share_plus.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import 'external_stub.dart' if (dart.library.io) 'external_io.dart';
import 'source.dart';

enum FileExport { download, share, open }

bool get androidDownload => !kIsWeb && defaultTargetPlatform == TargetPlatform.android;
// On iOS, Save to Files is part of the native share sheet.
bool get mobileShare => !kIsWeb && defaultTargetPlatform == TargetPlatform.iOS;
const _download = MethodChannel('net.tinyrack.unum/download');

Future<void> exportFile(
  BuildContext context,
  FileSource file, {
  FileExport action = FileExport.download,
  Uint8List? original,
}) async {
  if (!file.canExport) return;
  final external = action == FileExport.open;
  final share = action == FileExport.share || (!external && mobileShare);
  try {
    final location = external || share || androidDownload
        ? null
        : await getSaveLocation(suggestedName: file.name);
    if (!external && !share && !androidDownload && location == null) return;
    final bytes = original ?? await file.read();
    if (!context.mounted) return;
    if (external) {
      if (!await openCopy(file.name, bytes)) throw StateError('No handler');
      return;
    }
    final mime = file.mime ?? 'application/octet-stream';
    if (androidDownload && !share) {
      final saved = await _download.invokeMethod<bool>('save', {
        'name': file.name,
        'mime': mime,
        'bytes': bytes,
      });
      if (saved == null) throw StateError('Missing document result');
      if (saved && context.mounted) {
        TRToast.show(context, message: context.l10n.viewerSaved, variant: TRStatusVariant.success);
      }
      return;
    }
    final data = XFile.fromData(bytes, name: file.name, mimeType: mime);
    if (share) {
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
        message: external
            ? context.l10n.viewerOpenFailed
            : share
            ? context.l10n.viewerShareFailed
            : context.l10n.coreDownloadFailed,
        variant: TRStatusVariant.danger,
      );
    }
  }
}
