import 'dart:io';
import 'dart:typed_data';

import 'package:open_filex/open_filex.dart';
import 'package:path_provider/path_provider.dart';
import 'package:url_launcher/url_launcher.dart';

import 'source.dart';

final _copies = <Directory>{};
Future<void> clearOpenCopies() async {
  final pending = _copies.toList();
  _copies.clear();
  for (final dir in pending) {
    try {
      await dir.delete(recursive: true);
    } on FileSystemException {
      /* May be locked by an editor. */
    }
  }
}

Future<bool> openCopy(String name, Uint8List data) async {
  if (!canHandOff(name)) return false;
  final root = await getTemporaryDirectory();
  final folder = Directory('${root.path}/unum-open');
  await folder.create(recursive: true);
  await for (final item in folder.list(followLinks: false)) {
    if (item is Directory && DateTime.now().difference((await item.stat()).modified).inDays >= 1) {
      try {
        await item.delete(recursive: true);
      } on FileSystemException {
        /* Still in use. */
      }
    }
  }
  final dir = await folder.createTemp();
  _copies.add(dir);
  final file = await File('${dir.path}/$name').writeAsBytes(data, flush: true);
  // Avoid invoking a shell with an attachment name on desktop.
  if (Platform.isWindows || Platform.isMacOS || Platform.isLinux) return launchUrl(file.uri);
  final result = await OpenFilex.open(file.path);
  return result.type == ResultType.done;
}
