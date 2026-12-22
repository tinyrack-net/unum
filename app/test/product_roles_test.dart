import 'package:flutter_test/flutter_test.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/action_roles.dart';
import 'package:unum_app/src/text_roles.dart';

void main() {
  test('destructive approval takes precedence over sensitivity', () {
    for (final sensitive in [true, false]) {
      expect(AppAction.request(destructive: true, sensitive: sensitive), TRIntent.danger);
      expect(
        AppAction.request(destructive: false, sensitive: sensitive),
        sensitive ? TRIntent.warning : TRIntent.primary,
      );
    }
    expect(AppAction.approval(destructive: true), TRIntent.danger);
    expect(AppAction.approval(destructive: false), TRIntent.primary);
  });
  test('weekday and navigation selections share emphasis but not inactive surfaces', () {
    expect(AppAction.choice(true), AppAction.choice(true, navigation: true));
    expect(AppAction.choice(false).appearance, TRAppearance.outline);
    expect(AppAction.choice(false, navigation: true).appearance, TRAppearance.ghost);
  });
  test('host-styled labels inherit and status preserves truncation', () {
    expect(AppText.breadcrumb('root').variant, isNull);
    expect(AppText.dangerAction('leave').variant, isNull);
    expect(AppText.dangerAction('leave').color, TRTextColor.danger);
    final failure = AppText.status('error', failed: true, truncate: true);
    expect(failure.truncate, isTrue);
    expect(failure.variant, AppText.support('note').variant);
    expect(failure.color, TRTextColor.danger);
  });
}
