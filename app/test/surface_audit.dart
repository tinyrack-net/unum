import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Inspect actual mounted instances, across all registered scenarios. Comparing siblings
/// alone misses the case where every row loses the same gutter.
class SurfaceAudit {
  int headings = 0, forms = 0, groups = 0, rows = 0, inputs = 0, compact = 0;

  Rect testerRect(Element node) {
    final box = node.renderObject! as RenderBox;
    return box.localToGlobal(Offset.zero) & box.size;
  }

  void inspect(String scene) {
    for (final element in find.byType(TRSettingsSection).evaluate()) {
      final section = element.widget as TRSettingsSection;
      final scope = find.byElementPredicate((e) => identical(e, element));
      final caption = find.descendant(of: scope, matching: find.text(section.title)).evaluate().first;
      final style = (caption.renderObject! as RenderParagraph).text.style!;
      final reason = '$scene: ${section.title}';
      expect(section.title.trim(), isNotEmpty, reason: reason);
      final touch = TRUiDensityScope.of(element) == TRUiDensity.comfortable;
      expect(style.fontSize, touch ? 14 : 13, reason: reason);
      expect(style.height! * style.fontSize!, closeTo(touch ? 20 : 18, .01), reason: reason);
      expect(style.fontWeight, FontWeight.w600, reason: reason);
      expect(style.color, element.tinyrackTheme.textMuted, reason: reason);
      final frame = testerRect(element);
      final text = testerRect(caption);
      double start(Rect r) => Directionality.of(element) == TextDirection.rtl ? r.right : r.left;
      expect(start(text), closeTo(start(frame), .01), reason: reason);
      final bottom = section.description != null
          ? testerRect(find.descendant(of: scope, matching: find.text(section.description!)).evaluate().first)
                .bottom
          : section.trailing == null
          ? text.bottom
          : testerRect(
              find
                  .ancestor(
                    of: find.byElementPredicate((e) => identical(e, caption)),
                    matching: find.byType(Row),
                  )
                  .evaluate()
                  .first,
            ).bottom;
      final body = section.child;
      if (body != null) {
        final card = testerRect(find.descendant(of: scope, matching: find.byWidget(body)).evaluate().first);
        expect(card.left, closeTo(frame.left, .01), reason: reason);
        expect(card.right, closeTo(frame.right, .01), reason: reason);
        expect(card.top - bottom, closeTo(TRSpacing.of(element).sm, .01), reason: reason);
      } else {
        expect(frame.bottom - bottom, closeTo(TRSpacing.of(element).sm, .01), reason: reason);
      }
      headings++;
    }
    for (final element in find.byType(TRPaneHeader).evaluate()) {
      final header = element.widget as TRPaneHeader;
      expect(header.session, isTrue, reason: scene);
      expect(header.contentMaxWidth, isNull, reason: scene);
      expect(header.divider, isFalse, reason: scene);
      expect(header.description, isNull, reason: scene);
      if (header.title case Text title) {
        // Editor titles inherit the contract. Inspect the rendered paragraph,
        // not just values set explicitly on the Text constructor.
        final text = find
            .descendant(
              of: find.byElementPredicate((e) => identical(e, element)),
              matching: find.byWidget(title),
            )
            .evaluate()
            .single;
        final paragraph = text.renderObject! as RenderParagraph;
        expect(paragraph.maxLines, 1, reason: scene);
        expect(paragraph.overflow, TextOverflow.ellipsis, reason: scene);
      }
      final pane = element.findAncestorWidgetOfExactType<TRFloatingPane>();
      if (pane != null) {
        expect(pane.keepTitle, isTrue, reason: scene);
        expect(pane.titleSurface, isFalse, reason: scene);
      }
    }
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
      for (final child in children) {
        expect(
          child,
          isNot(
            anyOf(
              isA<TRButton>(),
              isA<TRCollapsible>(),
              isA<TRSettingsForm>(),
              isA<TRListCard>(),
              isA<TRSectionHeader>(),
              isA<TRSettingsSection>(),
            ),
          ),
          reason: '$scene: mixed controls inside ${host.runtimeType}',
        );
      }
      if (host is TRSettingsForm) forms++;
      if (host is TRSettingsGroup) groups++;
      final box = element.renderObject! as RenderBox;
      final rect = box.localToGlobal(Offset.zero) & box.size;
      final targets = children
          .where((w) => w is TRSelect || w is TRNavigationRow || w is TRDisclosureRow)
          .toSet();
      // Follow actual rendered builders too, not just the parent's widget list.
      // Stop at independent layouts: toolbar/select accessories aren't rows.
      void inspectSlot(Element node) {
        final w = node.widget;
        if (w is TRSelect || w is TRTextField || w is TRTextarea) {
          expect(
            children.any((child) => identical(child, w)),
            isTrue,
            reason:
                '$scene: ${w.runtimeType} is hidden inside a padded ${host.runtimeType} slot: ${node.describeOwnershipChain("slot")}',
          );
          final label = switch (w) {
            TRTextField() => w.label,
            TRSelect() => w.label,
            TRTextarea() => w.label,
            _ => null,
          };
          if (label != null) {
            final labels = find.descendant(
              of: find.byElementPredicate((e) => identical(e, node)),
              matching: find.text(label),
            );
            if (labels.evaluate().isNotEmpty) {
              final text = labels.evaluate().first.widget as Text;
              // Long inline editor labels can become stacked captions. Use
              // the actual editor baseline region, not the requested mode.
              final caption = labels.evaluate().first;
              final inline =
                  w is TRSelect && w.inlineValue ||
                  w is TRTextField &&
                      w.inlineValue &&
                      find
                          .descendant(
                            of: find.byElementPredicate((e) => identical(e, node)),
                            matching: find.byType(EditableText),
                          )
                          .evaluate()
                          .any(
                            (edit) => (testerRect(caption).center.dy - testerRect(edit).center.dy).abs() <= 1,
                          );
              if (inline) {
                final size = TRUiDensityScope.resolveSize(
                  node,
                  w is TRSelect ? w.uiSize : (w as TRTextField).uiSize,
                );
                expect(text.style?.fontSize, TRControlMetrics.fontSizeOf(size), reason: '$scene: $label');
              }
              expect(
                text.style?.color,
                inline ? node.tinyrackTheme.text : node.tinyrackTheme.textMuted,
                reason: '$scene: incorrect label contrast for $label (inline row: $inline)',
              );
            }
          }
          final box = node.renderObject! as RenderBox;
          final height = box.size.height;
          final reason = '$scene: ${w.runtimeType} $height';
          if (w is TRTextField || w is TRTextarea) {
            inputs++;
            expect(height, greaterThanOrEqualTo(48), reason: reason);
          }
          // Only constrain a simple single line. Error messages, long labels,
          // accessibility scaling and separate action targets can grow.
          if (w is TRTextField &&
              w.maxLines == 1 &&
              w.suffix == null &&
              w.trailingAction == null &&
              w.prefix == null &&
              w.help == null &&
              !w.reserveErrorSpace &&
              w.helperText == null &&
              w.errorText == null &&
              MediaQuery.textScalerOf(node).scale(14) == 14) {
            final lines = find.descendant(
              of: find.byElementPredicate((e) => identical(e, node)),
              matching: find.text(w.label ?? ''),
            );
            if (w.label == null ||
                (lines.evaluate().length == 1 &&
                    (lines.evaluate().single.renderObject! as RenderBox).size.height <= 20)) {
              compact++;
              final inline =
                  w.inlineValue &&
                  lines.evaluate().isNotEmpty &&
                  testerRect(lines.evaluate().single).center.dy == testerRect(node).center.dy;
              expect(height, w.label == null || inline ? 48 : 56, reason: reason);
            }
          }
          return;
        }
        if (w is TRNavigationRow ||
            w is TRDisclosureRow ||
            w is TRSettingsForm ||
            w is TRSettingsGroup ||
            w is TRDividedRows ||
            w is Row ||
            w is Wrap ||
            w is TRActionGroup ||
            w is TRCollapsible ||
            w is TRDisclosureButton) {
          return;
        }
        node.visitChildren(inspectSlot);
      }

      if (host is TRSettingsForm || host is TRDividedRows) element.visitChildren(inspectSlot);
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
    expect(headings, greaterThan(0));
    expect(forms, greaterThan(0));
    expect(groups, greaterThan(0));
    debugPrint(
      'Surface audit: $headings group headings, $forms forms, $groups groups, $rows direct rows, $inputs text inputs, $compact compact checks',
    );
    expect(rows, greaterThan(0));
    expect(inputs, greaterThan(0));
    expect(compact, greaterThan(0));
  }
}
