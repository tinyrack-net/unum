import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/core_client.dart';
import 'package:unum_app/src/demo/demo_session.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/capsules_page.dart';
import 'package:unum_app/src/pages/mcp_page.dart';
import 'package:unum_app/src/pages/settings_page.dart';
import 'package:unum_app/src/pages/vault_page.dart';
import 'package:unum_app/src/router.dart';
import 'package:unum_app/src/session.dart';

const _list = '/settings/vault';

class _Session extends DemoSession {
  _Session(this.missingServer) : super('settings.vault', _list, AppStage.ready);

  final bool missingServer;

  @override
  late final _Api api = _Api(config!, [
    SecretUsage('mcp', missingServer ? 'Missing server' : backend.fixtures.servers.first['title'] as String),
    SecretUsage('capsule', backend.fixtures.capsules.first),
    const SecretUsage('provider', 'Example AI'),
  ]);
}

class _Api extends CoreApi {
  _Api(super.config, this.links);
  final List<SecretUsage> links;

  @override
  Future<List<SecretUsage>> secretUsage(String id) async => links;
}

void main() {
  for (final kind in ['mcp', 'capsule', 'provider', 'missing mcp']) {
    testWidgets('Back from $kind usage returns to the same Vault detail then list', (t) async {
      final session = _Session(kind == 'missing mcp');
      addTearDown(session.dispose);
      final router = buildRouter(session);
      addTearDown(router.dispose);
      t.view.devicePixelRatio = 1;
      t.view.physicalSize = kind == 'provider' ? const Size(1280, 800) : const Size(430, 932);
      addTearDown(t.view.reset);
      await t.pumpWidget(
        MaterialApp.router(
          routerConfig: router,
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
        ),
      );
      await t.pumpAndSettle();

      final entry = session.backend.fixtures.secrets.first;
      final row = find.text(entry['name'] as String);
      await t.tap(row);
      await t.pumpAndSettle();
      final detail = '$_list/${entry['id']}';
      expect(router.state.uri.path, detail);
      final editor = t.state(find.byType(VaultDetailPage));
      if (kind == 'mcp') {
        await t.enterText(find.byType(EditableText).first, 'Unsaved name');
        await t.pumpAndSettle();
      }
      final usage = session.api.links.singleWhere(
        (link) => link.kind == (session.missingServer ? 'mcp' : kind),
      );
      final link = find.textContaining(' · ${usage.name}');
      await t.ensureVisible(link);
      await t.pumpAndSettle();
      await t.tap(link);
      await t.pumpAndSettle();
      expect(router.state.uri.toString(), switch (kind) {
        'mcp' => '$detail/usage/service/${session.backend.fixtures.servers.first['id']}',
        'missing mcp' => '$detail/usage/mcp',
        'capsule' => '$detail/usage/capsules/${Uri.encodeComponent(usage.name)}/manage',
        _ => '$detail/usage/model',
      });
      final page = switch (kind) {
        'mcp' => McpPage,
        'missing mcp' => McpSettings,
        'capsule' => CapsulesSettings,
        _ => ModelSettings,
      };
      expect(find.byType(page), findsOneWidget);

      if (kind == 'provider' || kind == 'missing mcp') {
        await t.tap(find.byType(SettingsUp));
      } else {
        await t.binding.handlePopRoute();
      }
      await t.pumpAndSettle();
      expect(router.state.uri.path, detail);
      expect(t.state(find.byType(VaultDetailPage)), same(editor));
      expect(t.widget<VaultDetailPage>(find.byType(VaultDetailPage)).id, entry['id']);
      expect(link, findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      if (kind == 'mcp') {
        expect(find.text('Unsaved name'), findsOneWidget);
        final l = t.element(find.byType(VaultDetailPage)).l10n;
        expect(find.text(l.discardChanges), findsOneWidget);
        await t.tap(find.text(l.commonDiscard));
        await t.pumpAndSettle();
      }
      expect(router.state.uri.path, _list);
      expect(row, findsOneWidget);
    });
  }
}
