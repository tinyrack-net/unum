import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/vault_page.dart';
import 'package:unum_app/src/session.dart';

class _Session extends AppSession {
  _Session() : super.demo() {
    stage = AppStage.ready;
    activity.resources.reload = null;
  }

  @override
  final _Api api = _Api();
}

class _Api extends Fake implements CoreApi {
  final entry = SecretInfo.fromJson({
    'id': 'login-1',
    'name': 'Example',
    'kind': 'login',
    'origin': 'https://example.test',
    'fields': ['username', 'password', 'totp_seed'],
    'updated_at': 0,
  });
  final calls = <Map<String, String>>[];
  final response = Completer<SecretInfo>();

  @override
  Future<List<SecretInfo>> secrets() async => [entry];

  @override
  Future<SecretInfo> updateSecret(SecretInfo secret, {required String name, Map<String, String>? fields}) {
    expect(secret.id, entry.id);
    calls.add(Map.of(fields!));
    return response.future;
  }
}

void main() {
  testWidgets('Vault replacement submits once on Done and clears both fields after failure', (t) async {
    final session = _Session();
    addTearDown(session.dispose);
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: Scaffold(body: VaultSettings(session: session)),
      ),
    );
    await t.pumpAndSettle();
    final l = t.element(find.byType(VaultSettings)).l10n;
    await t.tap(find.byIcon(LucideIcons.ellipsis));
    await t.pumpAndSettle();
    await t.tap(find.text(l.commonEdit));
    await t.pumpAndSettle();

    await t.tap(find.byType(TRSwitch));
    await t.pumpAndSettle();
    final fields = find.byType(EditableText);
    expect(fields, findsNWidgets(3));
    await t.enterText(fields.at(1), 'alice');
    await t.enterText(fields.last, 'example-password');
    await t.pump();
    expect(t.widget<EditableText>(fields.last).textInputAction, TextInputAction.done);
    final replace = find.ancestor(of: find.text(l.commonSave), matching: find.byType(TRButton));
    final press = t.widget<TRButton>(replace).onPressed!;
    expect(session.api.calls, isEmpty);
    await t.testTextInput.receiveAction(TextInputAction.done);
    expect(session.api.calls, [
      {'username': 'alice', 'password': 'example-password'},
    ]);
    // A tap can still reach the old callback before the loading state rebuilds.
    press();
    await t.pump();
    expect(session.api.calls, hasLength(1));

    session.api.response.completeError(const ApiException(400, 'Replacement failed'));
    await t.pumpAndSettle();
    expect(find.text('Replacement failed'), findsOneWidget);
    expect(t.widgetList<EditableText>(fields).map((field) => field.controller.text), ['Example', '', '']);
    expect(t.widget<TRButton>(replace).onPressed, isNotNull);
  });
}
