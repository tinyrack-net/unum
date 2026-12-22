import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/provider_dialog.dart';
import 'package:unum_app/src/session.dart';

class _Session extends Fake implements AppSession {
  @override
  final _Api api = _Api();
}

class _Api extends Fake implements CoreApi {
  final calls = <String>[];
  var response = Completer<LlmProviders>();

  @override
  Future<LlmProviders> saveProvider(PutLlmProvider provider, {String? id}) {
    calls.add('save:$id');
    return response.future;
  }

  @override
  Future<LlmProviders> deleteProvider(String id) {
    calls.add('delete:$id');
    return response.future;
  }
}

void main() {
  testWidgets('provider save and removal exclude each other through confirmation and recover on failure', (
    t,
  ) async {
    final session = _Session();
    final api = session.api;
    final provider = LlmProviderView.fromJson({
      'id': 'p',
      'name': 'Example',
      'preset': 'custom',
      'base_url': 'https://example.test',
      'model': 'test',
      'key_source': 'none',
      'header_names': [],
    });
    await t.pumpWidget(
      MaterialApp(
        localizationsDelegates: appDelegates,
        theme: TinyrackTheme.light(),
        home: const Scaffold(body: Text('home')),
      ),
    );
    final context = t.element(find.text('home'));
    final l = context.l10n;
    final result = showTREditor<LlmProviders>(
      context: context,
      builder: (_) =>
          ProviderDialog(session: session, presets: const [], provider: provider, canRemove: true),
    );
    await t.pumpAndSettle();
    VoidCallback action(String label) =>
        t.widget<TRButton>(find.ancestor(of: find.text(label), matching: find.byType(TRButton))).onPressed!;
    final prompt = find.byType(TRAlertDialog, skipOffstage: false);
    Future<void> choose(String label) async {
      await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text(label)));
      await t.pumpAndSettle();
    }

    // Retain the callbacks that can fire before disabled buttons rebuild.
    final remove = action(l.commonRemove);
    final save = action(l.settingsSaveChanges);
    remove();
    remove();
    save();
    await t.pumpAndSettle();
    expect(prompt, findsOneWidget);
    expect(api.calls, isEmpty);
    await choose(l.commonCancel);
    expect(prompt, findsNothing);

    action(l.settingsSaveChanges)();
    save();
    remove();
    await t.pump();
    expect(prompt, findsNothing);
    expect(api.calls, ['save:p']);
    api.response.completeError(const ApiException(400, 'Save failed'));
    await t.pumpAndSettle();
    expect(find.text('Save failed'), findsOneWidget);

    api.response = Completer<LlmProviders>();
    action(l.commonRemove)();
    await t.pumpAndSettle();
    await t.tap(find.descendant(of: find.byType(TRAlertDialog), matching: find.text(l.commonRemove)));
    await t.pump();
    remove();
    save();
    expect(api.calls, ['save:p', 'delete:p']);
    api.response.completeError(const ApiException(400, 'Delete failed'));
    await t.pumpAndSettle();
    expect(prompt, findsNothing);
    expect(find.text('Delete failed'), findsOneWidget);

    api.response = Completer<LlmProviders>();
    action(l.commonRemove)();
    await t.pumpAndSettle();
    final deleted = LlmProviders.fromJson({'presets': [], 'providers': []});
    api.response.complete(deleted);
    await choose(l.commonRemove);
    expect(api.calls, ['save:p', 'delete:p', 'delete:p']);
    expect(await result, same(deleted));
  });
}
