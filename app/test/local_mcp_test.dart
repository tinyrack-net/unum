import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:unum_app/src/device/this_computer.dart';
import 'package:unum_app/src/l10n/localization.dart';
import 'package:unum_app/src/pages/local_mcp.dart';

class Computer extends ThisComputer {
  Map<String, dynamic> saved = {};
  @override
  Map<String, dynamic> localServers(String? id) => {...saved};
  @override
  List mcpTools(String? id) => [];
  @override
  Future<void> saveMcp(String? id, Map<String, dynamic> servers, {String? refresh}) async {
    saved = servers;
    notifyListeners();
  }
}

void main() {
  for (final wsl in [false, true]) {
    testWidgets('local MCP form validates before saving (WSL: $wsl)', (t) async {
      final pc = Computer();
      addTearDown(pc.dispose);
      await t.pumpWidget(
        MaterialApp(
          localizationsDelegates: appDelegates,
          theme: TinyrackTheme.light(),
          home: Scaffold(
            body: ListenableBuilder(
              listenable: pc,
              builder: (_, _) => LocalMcpSection(computer: pc, name: 'Fixture', id: wsl ? 'test' : null),
            ),
          ),
        ),
      );
      await t.tap(find.text('Add server'));
      await t.pumpAndSettle();
      expect(find.text('Transport'), wsl ? findsNothing : findsOneWidget);
      await t.tap(find.text('Test and save'));
      await t.pumpAndSettle();
      expect(pc.saved, isEmpty);
      final inputs = find.byType(EditableText);
      await t.enterText(inputs.at(0), 'sample');
      await t.enterText(inputs.at(1), 'fixture');
      expect(t.widget<EditableText>(inputs.last).obscureText, isTrue);
      await t.tap(find.text('Test and save'));
      await t.pumpAndSettle();
      expect(pc.saved['sample']['command'], 'fixture');
      expect(find.text('sample'), findsOneWidget);
    });
  }
}
