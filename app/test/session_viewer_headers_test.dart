import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/files/viewer.dart';

import 'viewer_layout_test.dart' show open;

void main() {
  testWidgets('viewer header follows its split pane, not the desktop viewport', (t) async {
    const name = 'a long document name that must not wrap across header lines.dart';
    await open(t, [FileSource.memory(name, utf8.encode('void main() {}'))], 1024);
    await t.pumpAndSettle();
    final header = find.byType(TRPaneHeader);
    final title = find.descendant(of: header, matching: find.text(name));
    final close = find.descendant(of: header, matching: find.byIcon(LucideIcons.x));
    expect(t.getSize(header).width, lessThan(TRPaneHeader.compactWidth));
    expect(t.widget<TRPaneHeader>(header).description, isNull);
    expect(t.widget<Text>(title).maxLines, 1);
    expect(t.getCenter(close).dx, lessThan(t.getCenter(title).dx));
    t.view.physicalSize = const Size(1600, 720);
    await t.pumpAndSettle();
    expect(t.getSize(header).width, greaterThan(TRPaneHeader.compactWidth));
    expect(t.getCenter(close).dx, greaterThan(t.getCenter(title).dx));
    final icon = find.descendant(of: header, matching: find.byIcon(LucideIcons.fileCode));
    expect(t.widget<Icon>(icon).color, t.element(header).tinyrackTheme.textMuted);
  });
}
