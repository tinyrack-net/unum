import 'dart:ui' show SemanticsAction;

import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/semantics.dart' show SemanticsNode, DebugSemanticsDumpOrder;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/demo/options.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';
import 'package:unum_app/src/widgets.dart' show AppDensity, Section;

void main() {
  for (final width in [390.0, 1280.0]) {
    testWidgets('schedule editor separates blocks without moving inline labels at $width', (t) async {
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = Size(width, 2200);
      addTearDown(t.view.reset);
      final session = DemoSession(
        'settings.scheduled-tasks.edit',
        '/scheduled-tasks/item-0/edit',
        AppStage.ready,
      );
      addTearDown(session.dispose);
      final router = buildRouter(session);
      addTearDown(router.dispose);
      await t.pumpWidget(
        MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light().copyWith(
            platform: width == 390 ? TargetPlatform.android : TargetPlatform.windows,
          ),
          builder: (_, child) => AppDensity(child: child!),
        ),
      );
      await t.pumpAndSettle();
      final groups = find.byType(Section);
      expect(groups, findsNWidgets(4));
      Rect? previous;
      for (final group in [groups.first, groups.at(1), groups.at(2), groups.last]) {
        final section = t.widget<Section>(group);
        final header = t.getRect(find.descendant(of: group, matching: find.text(section.title)).first);
        final last = section.description == null
            ? header
            : t.getRect(find.descendant(of: group, matching: find.text(section.description!)).first);
        final card = t.getRect(find.descendant(of: group, matching: find.byType(TRSettingsForm)).first);
        expect(card.left, header.left);
        expect(card.right, header.right);
        expect(card.top - last.bottom, closeTo(TRSpacing.of(t.element(group)).sm, .01));
        if (previous != null) {
          expect(header.top - previous.bottom, closeTo(TRSpacing.of(t.element(group)).xl, .01));
        }
        previous = card;
      }
    });
  }
  for (final size in const [Size(320, 720), Size(390, 844), Size(1440, 960)]) {
    for (final page in ['mcp', 'vault', 'account', 'agents']) {
      testWidgets('settings.$page long names at ${size.width} / 1.3x', (t) async {
        t.view.devicePixelRatio = 1;
        t.view.physicalSize = size;
        addTearDown(t.view.reset);
        final dispatcher = t.platformDispatcher;
        dispatcher.textScaleFactorTestValue = 1.3;
        addTearDown(dispatcher.clearTextScaleFactorTestValue);
        final path = '/settings/$page';
        final session = DemoSession('settings.$page', path, AppStage.ready, {DemoFlag.longNames});
        addTearDown(session.dispose);
        final fixtures = session.backend.fixtures;
        // The stock agent scenario only has a single short default profile.
        final agents = [
          for (var i = 0; i < 4; i++) AgentProfile(id: 'agent-$i', name: fixtures.name('Review', i)),
        ];
        if (page == 'agents') {
          session.backend.resources['/api/agents'] = AgentProfiles(
            revision: 1,
            defaultId: agents.first.id,
            agents: agents,
          ).toJson();
        }
        final names = switch (page) {
          'agents' => [for (final a in agents) a.name],
          'account' => [for (final s in fixtures.sessions) s['name'] as String],
          'vault' => [for (final s in fixtures.secrets) s['name'] as String],
          _ => [for (final s in fixtures.servers) s['title'] as String],
        };
        final router = buildRouter(session);
        addTearDown(router.dispose);
        await t.pumpWidget(
          MaterialApp.router(
            routerConfig: router,
            builder: (_, child) => AppDensity(child: child!),
            localizationsDelegates: appDelegates,
            theme: TinyrackTheme.light(),
          ),
        );
        await t.pumpAndSettle();
        final issues = <String>[];
        final rows = <Rect>[];
        double? start;
        final targets = <Finder>[];
        for (final (i, name) in names.indexed) {
          final label = find.textContaining(name);
          final row = find.ancestor(of: label, matching: find.byType(TRNavigationRow));
          expect(row, findsOneWidget, reason: name);
          final item = t.widget<TRNavigationRow>(row);
          final bounds = t.getRect(row);
          rows.add(bounds);
          final title = t.getRect(label);
          final detail = t.getRect(find.byWidget(item.description!));
          final end = item.trailing == null ? null : t.getRect(find.byWidget(item.trailing!));
          start ??= title.left;
          void check(bool ok, String problem) {
            if (!ok) issues.add('row $i $problem: $bounds title=$title detail=$detail trailing=$end');
          }

          check(bounds.left >= 0 && bounds.right <= size.width && bounds.height > 0, 'outside pane');
          check((title.left - start).abs() < 1 && (detail.left - title.left).abs() < 1, 'text rails');
          check(title.bottom <= detail.top + 0.5, 'title overlaps detail');
          for (final box in [title, detail, ?end]) {
            check(!box.isEmpty && bounds.inflate(0.5).intersect(box) == box, 'slot outside row');
          }
          if (end != null) check(!end.overlaps(title) && !end.overlaps(detail), 'trailing overlap');
          // Names differ only at the end. A laid-out Text widget alone does
          // not prove its identifying suffix survived line clamping.
          expect(MediaQuery.textScalerOf(t.element(label)).scale(10), closeTo(13, 0.01));
          final paragraph = t.renderObject<RenderParagraph>(label);
          final suffix = paragraph.getBoxesForSelection(
            TextSelection(baseOffset: name.length - 1, extentOffset: name.length),
          );
          check(
            suffix.isNotEmpty &&
                suffix.last.right <= title.width + 0.5 &&
                suffix.last.bottom <= title.height + 0.5,
            'hidden suffix',
          );
          targets.add(page == 'agents' || page == 'vault' ? label : find.byWidget(item.trailing!));
        }
        rows.sort((a, b) => a.top.compareTo(b.top));
        for (var i = 1; i < rows.length; i++) {
          final a = rows[i - 1], b = rows[i];
          if (a.bottom > b.top + 0.5 || (a.left - b.left).abs() > 0.5 || (a.right - b.right).abs() > 0.5) {
            issues.add('row rails/overlap: $a and $b');
          }
        }
        for (final (i, target) in targets.indexed) {
          await Scrollable.ensureVisible(t.element(target), alignment: 0.5);
          await t.pumpAndSettle();
          // A menu or button can put the tap action on a child semantics
          // node, not the static row that owns the trailing slot.
          final actionLabel = switch (page) {
            'agents' || 'vault' => names[i],
            'mcp' => 'Use ${names[i]}',
            'account' when t.widget(target) is TRButton => 'Sign out',
            _ => 'Options for ${names[i]}',
          };
          if (t.widget(target) is TRMenu && size.width < 600) {
            final ctx = t.element(target);
            expect(MediaQuery.sizeOf(ctx).width, size.width);
            expect(TRUiDensityScope.of(ctx), TRUiDensity.comfortable);
            expect(t.getSize(target), const Size.square(48));
          }
          final hit = target.hitTestable().evaluate().isNotEmpty;
          final actions = _tapNodes(t.getSemantics(target)).toList();
          if (!hit || !actions.any((node) => node.label.contains(actionLabel))) {
            issues.add(
              'row $i ${t.getRect(target)} hit=$hit expected tap label "$actionLabel", '
              'tap nodes: ${actions.map((n) => "#${n.id} label=[${n.label}] parent=[${n.parent?.label}]").join(", ")}',
            );
          }
        }
        await t.tap(targets.last);
        await t.pumpAndSettle();
        switch (page) {
          case 'agents':
            expect(router.routeInformationProvider.value.uri.path, '$path/${agents.last.id}');
          case 'account':
            expect(find.text('This device will need to sign in again.'), findsOneWidget);
          case 'vault':
            expect(router.routeInformationProvider.value.uri.path, '$path/${fixtures.secrets.last['id']}');
            expect(t.widget<EditableText>(find.byType(EditableText).first).controller.text, names.last);
          case 'mcp':
            expect(fixtures.servers.last['enabled'], isTrue);
        }
        expect(issues, isEmpty);
      });
    }
  }
}

Iterable<SemanticsNode> _tapNodes(SemanticsNode node) sync* {
  if (node.getSemanticsData().hasAction(SemanticsAction.tap)) yield node;
  for (final child in node.debugListChildrenInOrder(DebugSemanticsDumpOrder.traversalOrder)) {
    yield* _tapNodes(child);
  }
}
