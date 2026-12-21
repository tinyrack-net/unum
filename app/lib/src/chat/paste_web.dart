import 'dart:js_interop';

import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart';
import 'package:web/web.dart' as web;

import 'attachments.dart';

// Native-only paths. Browser file handles must be obtained synchronously
// from the event, not via a second permission-gated clipboard read.
Future<List<XFile>> readFiles() => throw UnsupportedError('Use paste event');
Future<XFile> imageFile(Uint8List bytes) => throw UnsupportedError('Use paste event');

VoidCallback listen(DraftAttachments? Function() target) {
  void paste(web.ClipboardEvent event) {
    final draft = target();
    final data = event.clipboardData;
    if (draft == null || data == null || data.files.length == 0 || event.defaultPrevented) return;
    event.preventDefault();
    event.stopImmediatePropagation();
    final files = <XFile>[];
    for (var i = 0; i < data.files.length; i++) {
      final file = data.files.item(i)!;
      final name = file.name == 'image.png' || file.name.isEmpty && file.type == 'image/png'
          ? screenshotName('png')
          : file.name;
      files.add(XFile(web.URL.createObjectURL(file), name: name, length: file.size, mimeType: file.type));
    }
    draft.add(files).whenComplete(() {
      for (final file in files) {
        web.URL.revokeObjectURL(file.path);
      }
    });
  }

  final handler = paste.toJS;
  web.window.addEventListener('paste', handler, true.toJS);
  return () => web.window.removeEventListener('paste', handler, true.toJS);
}
