import 'dart:ui' show PointerDeviceKind;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/loading.dart';

import 'sidebar_activity_test.dart' show showChat;

Finder row(String title) => find.ancestor(of: find.text(title), matching: find.byType(TRNavigationRow));
Finder menu(Finder owner) => find.descendant(of: owner, matching: find.byType(TRMenu));

Future<void> settleTransition(WidgetTester t) async {
  await t.pump();
  await t.pump(const Duration(milliseconds: 400));
  await t.pump();
}

void main() {
  testWidgets('folded project represents the selected child until reopened', (t) async {
    await showChat(t, 'chat.activity');
    final folder = row('Workspace');
    final child = row('Build artifacts');
    void selected(Finder target) {
      expect(find.byWidgetPredicate((w) => w is TRNavigationRow && w.selected), findsOneWidget);
      expect(t.widget<TRNavigationRow>(target).selected, isTrue);
    }

    await t.tap(folder);
    await settleTransition(t);
    await t.tap(child);
    await settleTransition(t);
    selected(child);
    await t.tap(folder);
    await settleTransition(t);
    selected(folder);
    await t.tap(folder);
    await settleTransition(t);
    selected(child);
    await t.pumpWidget(const SizedBox());
  });
  testWidgets('project hover exposes new chat; keyboard can open the selected project menu', (t) async {
    await showChat(t, 'chat.activity');
    final folder = row('Workspace');
    final more = menu(folder);
    final frame = t.getRect(folder);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer();
    await mouse.moveTo(frame.center);
    await settleTransition(t);
    double opacity() => t
        .widget<AnimatedOpacity>(find.ancestor(of: more, matching: find.byType(AnimatedOpacity)).first)
        .opacity;
    expect(opacity(), 1);
    await t.tap(find.descendant(of: folder, matching: find.byType(TRIconButton)).first);
    await mouse.moveTo(const Offset(750, 500));
    await settleTransition(t);
    expect(t.widget<TRNavigationRow>(folder).selected, isTrue);
    expect(t.widget<TRNavigationRow>(row('Release review')).selected, isFalse);
    expect(opacity(), 0);
    Focus.of(t.element(find.descendant(of: folder, matching: find.text('Workspace')))).requestFocus();
    await t.pump();
    await t.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await t.sendKeyEvent(LogicalKeyboardKey.f10);
    await t.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await settleTransition(t);
    expect(opacity(), 1);
    expect(t.getRect(folder), frame);
    expect(find.text('Rename'), findsOneWidget);
    await t.sendKeyEvent(LogicalKeyboardKey.escape);
    await settleTransition(t);
    expect(find.text('Rename'), findsNothing);
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  testWidgets('pending rows reserve the loaded project, nested and global action rails', (t) async {
    final session = await showChat(t, 'chat.activity');
    await t.tap(row('Workspace'));
    await settleTransition(t);
    final rows = [row('Workspace'), row('Build artifacts'), row('Review changes'), row('Release review')];
    final frames = rows.map(t.getRect).toList();
    final slots = rows.map((r) => t.getRect(menu(r))).toList();
    final heading = find.byType(TRNavigationSection).first;
    final add = t.getRect(find.descendant(of: heading, matching: find.byType(TRIconButton)));
    session.conversations = null;
    session.activity.seed([]);
    await settleTransition(t);
    final pending = find.descendant(of: find.byType(LoadingRegion), matching: find.byType(TRNavigationRow));
    Finder icons(Finder parent) => find.descendant(
      of: parent,
      matching: find.byWidgetPredicate((w) => w is TRSkeleton && w.shape == TRSkeletonShape.rectangle),
    );
    for (var i = 0; i < rows.length; i++) {
      expect(t.getRect(pending.at(i)), frames[i]);
      expect(t.getRect(icons(pending.at(i)).last), slots[i]);
    }
    expect(t.getRect(icons(heading)), add);
    await t.pumpWidget(const SizedBox());
  }, variant: const TargetPlatformVariant({TargetPlatform.linux, TargetPlatform.android}));
}
