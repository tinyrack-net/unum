import '../command_lane.dart';
import '../action_roles.dart';
import '../text_roles.dart';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../queries.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../widgets.dart';
import 'policy_page.dart';

/// Profile rules are restrictions, never grants. Inherit is represented by
/// absence, including for disconnected services and previously unknown tools.
class AgentPermissions extends StatefulWidget {
  const AgentPermissions({
    required this.session,
    required this.rules,
    required this.disabled,
    required this.onChanged,
    super.key,
  });
  final AppSession session;
  final Map<String, String> rules;
  final bool disabled;
  final ValueChanged<Map<String, String>> onChanged;
  @override
  State<AgentPermissions> createState() => _AgentPermissionsState();
}

class _AgentPermissionsState extends State<AgentPermissions> with CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  List<McpServerInfo>? servers;
  final tool = TextEditingController();
  @override
  void dispose() {
    tool.dispose();
    super.dispose();
  }

  Future<void> load() => run(() async {
    servers = await widget.session.queries.fetch(Queries.mcpServers);
  });

  void change(String key, String? value) {
    if (widget.disabled || value == null) return;
    final next = {...widget.rules}..remove(key);
    if (value != 'inherit') next[key] = value;
    widget.onChanged(next);
  }

  Widget rule(String key, String label) {
    final l = context.l10n;
    return TRSelect<String>.controlled(
      key: ValueKey(key),
      inlineValue: true,
      presentation: TRSelectPresentation.adaptive(context),
      enabled: !widget.disabled,
      label: label,
      value: widget.rules[key] ?? 'inherit',
      items: [
        TRSelectItem(value: 'inherit', label: l.profileInherit),
        TRSelectItem(value: 'ask', label: l.policyAskFirst),
        TRSelectItem(value: 'deny', label: l.policyNeverAllow),
      ],
      onValueChange: (v) => change(key, v),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final groups = permissionGroups(context).entries
        .map((e) => (e.key, e.value.where((r) => !r.$1.contains('*')).toList()))
        .toList();
    groups.add((
      l.editorTools,
      [
        for (final key in const [
          'env_list',
          'env_status',
          'time_now',
          'ask_user',
          'request_credential',
          'device_list',
          'skill_list',
          'skill_read',
          'skill_tree',
          'browser_open',
          'browser_snapshot',
          'browser_click',
          'browser_type',
          'browser_press',
          'browser_fill_secret',
          'browser_enter_code',
          'browser_screenshot',
          'browser_scroll',
          'browser_back',
          'browser_close',
          'browser_request_help',
        ])
          (key, key),
      ],
    ));
    for (final server in servers ?? const <McpServerInfo>[]) {
      final prefix = 'service:${server.id}:';
      groups.add((
        server.name,
        [
          ('service:${server.id}', l.policyServicePermission),
          for (final t in server.tools) (serviceToolKey(prefix, t.name), t.name),
        ],
      ));
    }
    final known = groups.expand((g) => g.$2).map((r) => r.$1).toSet();
    final others = widget.rules.keys.where((k) => !known.contains(k)).toList();
    if (others.isNotEmpty) groups.add((l.policyPreviousExceptions, [for (final k in others) (k, k)]));
    final key = tool.text.trim();
    return TRSettingsForm(
      children: [
        TRDisclosureRow(
          label: Text(l.policyAdvancedPermissions),
          description: widget.rules.isEmpty ? null : Text(l.policyExceptionCount(widget.rules.length)),
          onOpenChange: (open) {
            if (open && servers == null) load();
          },
          content: TRFlowColumn.sections(
            children: [
              AppText.support(l.profileLimits),
              if (busy) const LoadingRegion(child: LoadingField()),
              if (error != null)
                SettingsErrorState(error!, title: l.policyCouldNotLoadPermissions, retry: load),
              TRFlowColumn.pageGroups(
                children: [
                  for (final (title, items) in groups)
                    if (items.isNotEmpty)
                      Section(
                        title: title,
                        child: TRDividedRows(children: [for (final (key, label) in items) rule(key, label)]),
                      ),
                ],
              ),
              TRFlowColumn.related(
                children: [
                  TRTextField(
                    label: l.profileTool,
                    controller: tool,
                    enabled: !widget.disabled,
                    onChanged: (_) => setState(() {}),
                  ),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TRButton(
                      appearance: AppAction.alternative,
                      onPressed:
                          key.isEmpty ||
                              RegExp(r'[\s*\x00]').hasMatch(key) ||
                              widget.rules.containsKey(key) ||
                              widget.disabled
                          ? null
                          : () {
                              change(key, 'ask');
                              tool.clear();
                            },
                      child: Text(l.profileAddRule),
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
