import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:unum_app/src/l10n/localization.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../loading.dart';

class SubagentsPage extends StatefulWidget {
  const SubagentsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<SubagentsPage> createState() => _SubagentsPageState();
}

class _SubagentsPageState extends State<SubagentsPage> with SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final api = widget.session.api;
  SubagentSettings? settings;

  @override
  void initState() {
    super.initState();
    settings = widget.session.queries.peek(Queries.subagentSettings);

    watchResources(widget.session, {'settings'}, () async {
      if (busy) throw const RetryResource();
      await load();
      if (error != null) throw const RetryResource();
    });
    load();
  }

  Future<void> load() => run(() async {
    settings = await widget.session.queries.fetch(Queries.subagentSettings);
  });

  @override
  Widget build(BuildContext context) {
    final s = settings;
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.subagents),
      error: error,
      retry: s == null ? load : null,
      children: [
        if (s != null || busy)
          TRSettingsGroup(
            children: [
              if (s == null)
                TRNavigationRow.staticContent(
                  label: Text(context.l10n.agentsEnable),
                  description: Text(context.l10n.agentsDelegationHint),
                  trailing: const LoadingRegion(child: loadingSwitch),
                )
              else
                TRNavigationRow.toggle(
                  label: Text(context.l10n.agentsEnable),
                  description: Text(context.l10n.agentsDelegationHint),
                  checked: s.enabled,
                  onChanged: busy
                      ? null
                      : (v) => run(() async => settings = await api.updateSubagents(enabled: v)),
                ),
            ],
          ),
      ],
    );
  }
}
