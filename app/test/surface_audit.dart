import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Inspect actual mounted instances, across all registered scenarios. Comparing siblings
/// alone misses the case where every row loses the same gutter.
class SurfaceAudit {
  int forms = 0, groups = 0, rows = 0;

  void inspect(String scene) {
    for (final element
        in find
            .byWidgetPredicate((w) => w is TRSettingsForm || w is TRSettingsGroup || w is TRDividedRows)
            .evaluate()) {
      final host = element.widget;
      final children = switch (host) {
        TRSettingsForm() => host.children,
        TRSettingsGroup() => host.children,
        TRDividedRows() => host.children,
        _ => throw StateError('Unexpected host'),
      };
      if (children.isEmpty) continue;
      if (host is TRSettingsForm) forms++;
      if (host is TRSettingsGroup) groups++;
      final box = element.renderObject! as RenderBox;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      final targets = children
          .where((w) => w is TRSelect || w is TRNavigationRow || w is TRDisclosureRow)
          .toSet();
      if (targets.isEmpty) continue;
      void visit(Element node) {
        if (!targets.contains(node.widget)) {
          node.visitChildren(visit);
          return;
        }
        final child = node.renderObject! as RenderBox;
        final bounds = child.localToGlobal(Offset.zero) & child.size;
        final context = '$scene ${host.runtimeType} $rect → ${node.widget.runtimeType} $bounds';
        expect(bounds.left, closeTo(rect.left, .01), reason: context);
        expect(bounds.right, closeTo(rect.right, .01), reason: context);
        expect(bounds.height, greaterThan(0), reason: context);
        rows++;
      }

      element.visitChildren(visit);
    }
  }

  void verify() {
    expect(forms, greaterThan(0));
    expect(groups, greaterThan(0));
    debugPrint('Surface audit: $forms forms, $groups groups, $rows direct rows');
    expect(rows, greaterThan(0));
  }
}
