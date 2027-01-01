import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/settings_framework.dart';
import 'package:unum_app/src/l10n/localization.dart';

void main() {
  testWidgets('header, Ctrl+S and Cmd+S share the same draft gate', (t) async {
    var saves = 0, validations = 0;
    for (final feedback in [false, true]) {
      for (final dirty in [false, true]) {
        for (final valid in [false, true]) {
          for (final busy in [false, true]) {
            final enabled = dirty && valid && !busy;
            final pattern = Editing(
              label: 'Save',
              dirty: dirty,
              valid: valid,
              busy: busy,
              save: () => saves++,
              onInvalidSubmit: feedback ? () => validations++ : null,
            );
            await t.pumpWidget(
              MaterialApp(
                theme: TinyrackTheme.light(),
                localizationsDelegates: appDelegates,
                home: Scaffold(
                  body: SettingsPage(
                    key: UniqueKey(),
                    pattern: pattern,
                    heading: const SettingsHeading.secondary('Draft'),
                    children: [Focus(autofocus: true, child: const Text('Editor'))],
                  ),
                ),
              ),
            );
            await t.pump();
            final start = saves;
            final before = validations;
            final canValidate = dirty && !valid && !busy && feedback;
            expect(pattern.save != null, enabled);
            expect(pattern.actions.single.onPressed != null, enabled || canValidate);
            pattern.actions.single.onPressed?.call();
            for (final key in [LogicalKeyboardKey.controlLeft, LogicalKeyboardKey.metaLeft]) {
              await t.sendKeyDownEvent(key);
              await t.sendKeyEvent(LogicalKeyboardKey.keyS);
              await t.sendKeyUpEvent(key);
            }
            expect(validations - before, canValidate ? 3 : 0);
            expect(saves - start, enabled ? 3 : 0, reason: 'dirty=$dirty valid=$valid busy=$busy');
          }
        }
      }
    }
  });

  test('destructive rows do not navigate and cannot start while editing or busy', () {
    for (final dirty in [false, true]) {
      for (final busy in [false, true]) {
        final row = settingsDangerRow(label: 'Delete', dirty: dirty, busy: busy, onPressed: () {});
        expect(row.disclosure, isFalse);
        expect(row.onPressed != null, !dirty && !busy);
      }
    }
  });
}
