import '../command_lane.dart';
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

class _SubagentsPageState extends State<SubagentsPage> with CommandLane, SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final api = widget.session.api;
  SubagentSettings? settings;
  // Background reads leave the switch usable. A change supersedes them.
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    settings = widget.session.queries.peek(Queries.subagentSettings);

    watchResources(widget.session, {'settings'}, () async {
      if (busy || settings == null) {
        if (!busy) await load();
        if (busy || error != null || settings == null) throw const RetryResource();
        return;
      }
      final generation = _generation;
      try {
        final next = await widget.session.queries.fresh(Queries.subagentSettings);
        if (!mounted) return;
        if (busy || generation != _generation) throw const RetryResource();
        setState(() {
          settings = next;
          error = null;
        });
      } on ApiException catch (e) {
        if (e.unauthorized) rethrow;
        if (!mounted) return;
        if (!busy && generation == _generation) setState(() => readFailed(e.message, load));
        throw const RetryResource();
      }
    });
    load();
  }

  Future<void> load() => runRead(() async {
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
      retry: retryRead,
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
                      : (v) {
                          _generation++;
                          run(() async => settings = await api.updateSubagents(enabled: v));
                        },
                ),
            ],
          ),
      ],
    );
  }
}
