import 'dart:js_interop';

import 'package:file_selector/file_selector.dart';
import 'package:material_ui/material_ui.dart';
import 'package:web/web.dart' as web;

// Intercept before desktop_drop's global handlers: they treat text as files
// and recursively read directory contents before reporting a drop.
class FileTarget extends StatefulWidget {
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
  State<FileTarget> createState() => _FileTargetState();
}

class _FileTargetState extends State<FileTarget> {
  static const _events = ['dragenter', 'dragover', 'dragleave', 'drop', 'dragend'];
  late final _listener = _handle.toJS;

  @override
  void initState() {
    super.initState();
    for (final type in _events) {
      web.window.addEventListener(type, _listener, true.toJS);
    }
  }

  @override
  void dispose() {
    for (final type in _events) {
      web.window.removeEventListener(type, _listener, true.toJS);
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => widget.child;

  void _handle(web.DragEvent event) {
    if (event.type == 'dragleave' || event.type == 'dragend') {
      if (event.relatedTarget == null) widget.hover(false);
      return;
    }
    final data = event.dataTransfer;
    if (data == null || !data.types.toDart.any((t) => t.toDart == 'Files')) return;
    event.preventDefault();
    event.stopPropagation();
    if (!widget.enabled) {
      data.dropEffect = 'none';
      return;
    }
    final box = context.findRenderObject() as RenderBox;
    final point = Offset(event.clientX.toDouble(), event.clientY.toDouble());
    final inside = box.hasSize && box.paintBounds.contains(box.globalToLocal(point));
    if (event.type != 'drop') data.dropEffect = inside ? 'copy' : 'none';
    widget.hover(inside && event.type != 'drop');
    if (event.type != 'drop' || !inside) return;
    final files = <XFile>[];
    var folder = false;
    for (var i = 0; i < data.items.length; i++) {
      final item = data.items[i];
      if (item.kind != 'file') continue;
      if (item.webkitGetAsEntry()?.isDirectory == true) {
        folder = true;
        continue;
      }
      final file = item.getAsFile();
      if (file != null) {
        files.add(
          XFile(web.URL.createObjectURL(file), name: file.name, length: file.size, mimeType: file.type),
        );
      }
    }
    if (folder) widget.onFolder();
    if (files.isNotEmpty) {
      widget.onFiles(files).whenComplete(() {
        for (final file in files) {
          web.URL.revokeObjectURL(file.path);
        }
      });
    }
  }
}
