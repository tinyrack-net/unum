import 'dart:ui' show PointerDeviceKind, ViewFocusEvent, ViewFocusState, ViewFocusDirection;

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/main.dart';
import 'package:unum_app/src/activity.dart';
import 'package:unum_app/src/chat/chat_page.dart';
import 'package:unum_app/src/chat/result_visibility.dart';
import 'package:unum_app/src/core_client.dart' show TurnPhase;
import 'package:unum_app/src/demo/demo_panel.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/router.dart';

Future<DemoSession> showChat(WidgetTester t, String scenario, {bool mobile = false}) async {
  t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  SharedPreferences.setMockInitialValues({});
  t.view.devicePixelRatio = 1;
  t.view.physicalSize = mobile ? const Size(390, 844) : const Size(1280, 800);
  addTearDown(t.view.reset);
  final session = Scenario.find(scenario)!.create();
  addTearDown(session.dispose);
  await t.pumpWidget(UnumApp(session: session));
  await t.pump();
  await t.pump(const Duration(milliseconds: 500));
  await t.pump();
  return session;
}

void main() {
  testWidgets('progress updates only the affected conversation and selection follows navigation', (t) async {
    final session = await showChat(t, 'chat.activity');
    TRNavigationRow row(String title) => t.widget<TRNavigationRow>(
      find.ancestor(of: find.text(title), matching: find.byType(TRNavigationRow)),
    );
    final current = row('Release review');
    final audit = row('Dependency audit');
    final other = row('Translation review');
    expect(current.selected, isTrue);
    session.activity.seed([
      for (final item in session.activity.all)
        item.id == 'audit' ? item.withPhase(TurnPhase.executing) : item,
    ]);
    await t.pump();
    expect(row('Release review'), same(current));
    expect(row('Translation review'), same(other));
    expect(row('Dependency audit'), isNot(same(audit)));
    expect(
      find.byWidgetPredicate((w) => w is TRTooltip && w.message == 'Working on your request…'),
      findsOneWidget,
    );
    await t.tap(find.text('Dependency audit'));
    await t.pump();
    await t.pump(const Duration(milliseconds: 250));
    expect(row('Release review').selected, isFalse);
    expect(row('Dependency audit').selected, isTrue);
    expect(row('Translation review'), same(other));
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('desktop activity shares the menu slot and returns after dismissal', (t) async {
    final session = await showChat(t, 'chat.activity');
    expect(find.byType(TRChatConnectionDot), findsNothing);
    final title = find.text('Dependency audit');
    final row = find.ancestor(of: title, matching: find.byType(TRNavigationRow));
    final menu = find.descendant(of: row, matching: find.byType(TRMenu));
    final spinner = find.descendant(of: row, matching: find.byType(TRSpinner));
    double opacity(Finder child) => t
        .widget<AnimatedOpacity>(find.ancestor(of: child, matching: find.byType(AnimatedOpacity)).first)
        .opacity;
    final bounds = t.getRect(title);
    expect(t.getSize(menu), const Size.square(32));
    expect(t.getSize(spinner), const Size.square(12));
    expect(t.getCenter(spinner), t.getCenter(menu));
    expect(opacity(menu), 0);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer();
    await mouse.moveTo(bounds.center);
    await t.pump();
    expect(opacity(menu), 1);
    expect(opacity(spinner), 0);
    expect(t.getRect(title), bounds);
    await t.tap(menu);
    await t.pump();
    await mouse.moveTo(const Offset(700, 500));
    await t.pump();
    expect(opacity(menu), 1);
    session.activity.seed([ConversationActivity(id: 'audit', outcome: 'completed', resultSeq: 1)]);
    await t.pump();
    expect(find.text('Delete'), findsOneWidget);
    await t.tapAt(const Offset(700, 500));
    await t.pump();
    await t.pump(const Duration(milliseconds: 200));
    expect(opacity(menu), 0);
    final dot = find.descendant(
      of: row,
      matching: find.byWidgetPredicate((w) => w is TRTooltip && w.message == 'Unread result'),
    );
    expect(t.getCenter(dot), t.getCenter(menu));
    expect(t.getRect(title), bounds);
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('folded project activity aligns with the session menu and yields to actions', (t) async {
    final session = await showChat(t, 'chat.activity');
    final row = find.ancestor(of: find.text('Workspace'), matching: find.byType(TRNavigationRow));
    final menu = find.descendant(of: row, matching: find.byType(TRMenu));
    final audit = find.ancestor(of: find.text('Dependency audit'), matching: find.byType(TRNavigationRow));
    final slot = t.getCenter(menu);
    final frame = t.getRect(row);
    final folder = t.getRect(find.descendant(of: row, matching: find.byType(Icon)).first);
    final more = t.getRect(find.descendant(of: menu, matching: find.byType(Icon)).first);
    expect(frame.right - more.right, closeTo(folder.left - frame.left, .01));
    final heading = find.byType(TRNavigationSection).first;
    final add = t.getRect(find.descendant(of: heading, matching: find.byType(Icon)).first);
    expect(add.right, closeTo(more.right, .01));
    expect(slot.dx, t.getCenter(find.descendant(of: audit, matching: find.byType(TRMenu))).dx);
    Finder marker(String label) => find.descendant(
      of: row,
      matching: find.byWidgetPredicate((w) => w is TRTooltip && w.message == label),
    );
    expect(t.getCenter(marker('Waiting for your response')), slot);
    session.activity.seed([ConversationActivity(id: 'build', state: 'running')]);
    await t.pump();
    final spinner = find.descendant(of: row, matching: find.byType(TRSpinner));
    expect(t.getCenter(spinner), slot);
    final mouse = await t.createGesture(kind: PointerDeviceKind.mouse);
    addTearDown(mouse.removePointer);
    await mouse.addPointer();
    await mouse.moveTo(t.getCenter(row));
    await t.pump();
    double opacity(Finder child) => t
        .widget<AnimatedOpacity>(find.ancestor(of: child, matching: find.byType(AnimatedOpacity)).first)
        .opacity;
    expect(opacity(spinner), 0);
    await t.tap(menu);
    await t.pump();
    await mouse.moveTo(const Offset(700, 500));
    await t.pump();
    expect(opacity(menu), 1);
    await t.tapAt(const Offset(700, 500));
    await t.pump();
    await t.pump(const Duration(milliseconds: 200));
    expect(opacity(spinner), 1);
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a folded project summarizes its chats, expanded rows show their own signals', (t) async {
    await showChat(t, 'chat.activity');
    Finder labels(String text) => find.byWidgetPredicate((w) => w is TRTooltip && w.message == text);
    expect(labels('Waiting for your response'), findsNWidgets(2));
    expect(labels('In progress'), findsOneWidget);
    expect(labels('Unread result'), findsOneWidget);
    expect(labels('Unread failure or interruption'), findsOneWidget);
    await t.tap(find.text('Workspace'));
    await t.pump();
    expect(find.text('Review changes'), findsOneWidget);
    expect(labels('Waiting for your response'), findsNWidgets(2));
    expect(labels('In progress'), findsNWidgets(2));
    // Opening a scrollable popup must not read the folder state as its offset.
    await t.pump(const Duration(milliseconds: 400));
    final project = find.ancestor(of: find.text('Workspace'), matching: find.byType(TRNavigationRow));
    await t.tap(find.descendant(of: project, matching: find.byType(TRMenu)));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('Rename'), findsOneWidget);
    await t.tapAt(const Offset(700, 500));
    await t.pump();
    await t.pump(const Duration(milliseconds: 300));
    expect(find.text('Review changes'), findsOneWidget);
    await t.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('phone menu stays plain as global activity changes', (t) async {
    final session = await showChat(t, 'chat.activity', mobile: true);
    void expectPlainHeader() {
      final trigger = t.widget<TRAppShellTrigger>(find.byType(TRAppShellTrigger));
      expect(trigger.label, 'Open navigation');
      expect(trigger.icon, isA<Icon>());
      expect(find.byType(TRChatConnectionDot), findsNothing);
    }

    expectPlainHeader();
    session.activity.seed([ConversationActivity(id: 'audit', state: 'running')]);
    await t.pump();
    expectPlainHeader();
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a stale snapshot does not loop or acknowledge an unseen result', (t) async {
    final s = await showChat(t, 'chat.markdown');
    await t.pumpAndSettle();
    s.activity.seed([ConversationActivity(id: 'demo', outcome: 'completed', resultSeq: 1)]);
    await t.pumpAndSettle(
      const Duration(milliseconds: 100),
      EnginePhase.sendSemanticsUpdate,
      const Duration(seconds: 5),
    );
    expect(s.activity['demo']!.unread, isTrue);
    s.backend.resultSequences['demo'] = 2;
    s.activity.seed([ConversationActivity(id: 'demo', outcome: 'completed', resultSeq: 2)]);
    await t.pumpAndSettle();
    expect(s.activity['demo']!.readSeq, 2);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('the mobile drawer hides the active result until closed', (t) async {
    final s = await showChat(t, 'chat.markdown', mobile: true);
    await t.pumpAndSettle();
    final controller = t.widget<TRAppShell>(find.byType(TRAppShell)).controller!;
    controller.openMobileNavigation();
    await t.pumpAndSettle();
    s.backend.resultSequences['demo'] = 2;
    s.activity.seed([ConversationActivity(id: 'demo', outcome: 'failed', resultSeq: 2)]);
    await t.pumpAndSettle();
    expect(s.activity['demo']!.unread, isTrue);
    controller.closeMobileNavigation();
    await t.pumpAndSettle();
    expect(s.activity['demo']!.readSeq, 2);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('a result is not read behind settings or before the refreshed transcript paints', (t) async {
    final s = await showChat(t, 'chat.markdown');
    await t.pumpAndSettle();
    final router = GoRouter.of(t.element(find.byType(ChatPage)));
    router.go(Routes.settings);
    await t.pumpAndSettle();
    s.backend.resultSequences['demo'] = 1;
    s.activity.seed([ConversationActivity(id: 'demo', outcome: 'completed', resultSeq: 1)]);
    await t.pumpAndSettle();
    expect(s.activity['demo']!.unread, isTrue);
    router.go(Routes.conversation('demo'));
    await t.pump();
    expect(s.activity['demo']!.unread, isTrue);
    await t.pumpAndSettle();
    expect(s.activity['demo']!.unread, isFalse);
    await t.pumpWidget(const SizedBox());
  });

  testWidgets('unfocused or inactive chats retry on resume, only at the newest result', (t) async {
    final s = await showChat(t, 'chat.long');
    await t.pumpAndSettle();
    final position = Scrollable.of(t.element(find.byType(ResultVisibility)), axis: Axis.vertical).position;
    await t.dragFrom(const Offset(780, 350), const Offset(0, 120));
    await t.pumpAndSettle();
    expect(position.extentAfter, greaterThan(1));
    s.backend.resultSequences['demo'] = 1;
    s.activity.seed([ConversationActivity(id: 'demo', outcome: 'completed', resultSeq: 1)]);
    await t.pumpAndSettle();
    expect(s.activity['demo']!.unread, isTrue);
    void focus(ViewFocusState state) => t.binding.handleViewFocusChanged(
      ViewFocusEvent(viewId: t.view.viewId, state: state, direction: ViewFocusDirection.undefined),
    );
    focus(ViewFocusState.unfocused);
    position.jumpTo(position.maxScrollExtent);
    await t.pumpAndSettle();
    expect(s.activity['demo']!.unread, isTrue);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    focus(ViewFocusState.focused);
    await t.pumpAndSettle();
    expect(s.activity['demo']!.unread, isTrue);
    t.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await t.pumpAndSettle();
    expect(s.activity['demo']!.readSeq, 1);
    await t.pumpWidget(const SizedBox());
  });
}
