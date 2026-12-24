import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/update_dialog.dart';
import 'package:unum_app/src/l10n/localization.dart';

Widget app(Widget child) => MaterialApp(
  locale: const Locale('ko'),
  theme: TinyrackTheme.dark(),
  supportedLocales: AppLocalizations.supportedLocales,
  localizationsDelegates: appDelegates,
  home: Scaffold(body: child),
);

void main() {
  testWidgets('only a running host warns about the local server', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 720));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    for (final role in UpdateRole.values) {
      await tester.pumpWidget(app(UpdatePrompt(version: '0.1.3', role: role)));
      await tester.pumpAndSettle();
      expect(find.textContaining('로컬 서버'), role == UpdateRole.host ? findsOneWidget : findsNothing);
      expect(find.textContaining('종료'), role == UpdateRole.mobile ? findsNothing : findsOneWidget);
      expect(find.text('나중에'), findsOneWidget);
      expect(find.text(role == UpdateRole.mobile ? '업데이트' : '업데이트 후 다시 시작'), findsOneWidget);
      expect(find.textContaining('자동으로 다시 시작'), role == UpdateRole.mobile ? findsNothing : findsOneWidget);
    }
  });

  testWidgets('show a percentage only during transfer', (tester) async {
    for (final (percent, label) in [
      (0, '다운로드 중…'),
      (42, '다운로드 중 · 42%'),
      (100, '파일 확인 중…'),
      (null, '설치 준비 중…'),
    ]) {
      await tester.pumpWidget(app(UpdateProgress(version: '0.1.3', percent: percent)));
      await tester.pump();
      expect(find.text(label), findsOneWidget);
      expect(tester.widget<TRProgress>(find.byType(TRProgress)).value, percent == 42 ? 42.0 : null);
    }
  });
}
