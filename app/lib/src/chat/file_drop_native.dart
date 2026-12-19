import 'dart:io';

import 'package:desktop_drop/desktop_drop.dart';
import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';

class FileTarget extends StatelessWidget {
  const FileTarget({
    super.key,
    required this.enabled,
    required this.hover,
    required this.onFiles,
    required this.onFolder,
    required this.child,
  });
  final bool enabled;
  final ValueChanged<bool> hover;
  final Future<void> Function(List<XFile>) onFiles;
  final VoidCallback onFolder;
  final Widget child;

  @override
  Widget build(BuildContext context) => DropTarget(
    enable: enabled,
    onDragEntered: (_) => hover(true),
    onDragExited: (_) => hover(false),
    onDragDone: (event) {
      // Windows and Linux also deliver directories as plain paths.
      final files = event.files
          .where((item) => item is! DropItemDirectory && !FileSystemEntity.isDirectorySync(item.path))
          .toList();
      if (files.length != event.files.length) onFolder();
      if (files.isNotEmpty) onFiles(files);
    },
    child: child,
  );
}
