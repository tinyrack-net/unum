import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../widgets.dart';

const _modes = [
  ('ask', 'Ask', 'Check with me before making changes. Reading and browsing don’t need approval.'),
  (
    'smart',
    'Smart · Recommended',
    'Handle routine work automatically. Ask before deleting skills, running unfamiliar commands or taking actions with unclear effects.',
  ),
  (
    'auto',
    'Auto',
    'Run allowed actions without asking, even if they change files or send information to others.',
  ),
];
const _groups = {
  'Files & workspaces': [
    ('env_exec', 'Run commands'),
    ('env_write_file', 'Create or replace files'),
    ('env_read_file', 'Read files'),
    ('env_list_dir', 'Browse folders'),
    ('env_snapshot', 'Save snapshots'),
    ('env_repair', 'Stop, restart or restore a workspace'),
  ],
  'Web & devices': [
    ('browser_*', 'Use the browser'),
    ('device_*', 'Use features shared by my devices'),
    ('mcp__*', 'Use connected services'),
  ],
  'Notes': [
    ('notes_search', 'Search saved notes'),
    ('notes_read', 'Read saved notes'),
    ('notes_write', 'Create or update notes'),
  ],
  'Skills & connections': [
    ('skill_write', 'Create or update skills'),
    ('skill_install', 'Install skills'),
    ('skill_delete', 'Delete skills'),
    ('mcp_add', 'Add a service'),
  ],
};
const _labels = {'auto': 'Always allow', 'ask': 'Ask first', 'deny': 'Never allow'};

class PolicySettings extends StatefulWidget {
  const PolicySettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<PolicySettings> createState() => _PolicySettingsState();
}

// Both settings screens save the same versioned document. Never optimistically
// display a grant: a concurrent edit or failed write must leave the old value.
mixin _PolicyEditor<T extends StatefulWidget> on State<T> {
  AppSession get session;
  ToolPolicy? policy;
  bool saving = false;
  String? error;
  Future<void> loadPolicy() async {
    try {
      final p = await session.api.policy();
      if (mounted) {
        setState(() {
          policy = p;
          error = null;
        });
      }
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await session.unauthorized();
        return;
      }
      if (mounted) setState(() => error = e.message);
    }
  }

  Future<void> save(ToolPolicy next) async {
    if (saving) return;
    setState(() => saving = true);
    try {
      final saved = await session.api.savePolicy(next);
      if (mounted) setState(() => policy = saved);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await session.unauthorized();
      } else if (mounted) {
        snack(context, 'Could not save permission. ${e.message}');
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget get loading => error == null
      ? const Center(child: TRSpinner())
      : Column(
          children: [
            ErrorAlert(error!, title: 'Could not load permissions'),
            TRButton(appearance: TRAppearance.outline, onPressed: loadPolicy, child: const Text('Try again')),
          ],
        );

  Widget rule(String key, String label, {String? description, String? legacy, bool readOnly = false}) {
    final p = policy!;
    final remembered = 'read:$key';
    final value = p.rules[key] ?? (readOnly ? p.rules[remembered] : null) ?? p.rules[legacy] ?? 'inherit';
    final select = TRSelect<String>.controlled(
      enabled: !saving,
      items: [
        const TRSelectItem(value: 'inherit', label: 'Use default'),
        for (final item in _labels.entries) TRSelectItem(value: item.key, label: item.value),
      ],
      value: value,
      onValueChange: (v) {
        if (v == null || saving) return;
        final rules = {...p.rules}
          ..remove(key)
          ..remove(remembered);
        if (legacy != null) rules.remove(legacy);
        if (v != 'inherit') rules[key] = v;
        save(p.change(rules: rules));
      },
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.small),
      child: LayoutBuilder(
        builder: (context, c) {
          final text = Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              TRText(label),
              if (description != null)
                TRText(description, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
            ],
          );
          final control = Semantics(label: label, child: select);
          if (c.maxWidth < 480) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.small,
              children: [text, control],
            );
          }
          return Row(
            spacing: TRSpacing.medium,
            children: [
              Expanded(child: text),
              SizedBox(width: TRMeasurements.measureMd, child: control),
            ],
          );
        },
      ),
    );
  }
}

class _PolicySettingsState extends State<PolicySettings> with _PolicyEditor {
  @override
  AppSession get session => widget.session;
  @override
  void initState() {
    super.initState();
    loadPolicy();
  }

  Future<void> _reset() async {
    final p = policy!;
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: const Text('Reset permissions?'),
        description: const Text(
          'Switch to Smart and remove all exceptions, including blocked actions and service rules. Device and service switches won’t change.',
        ),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: const Text('Reset permissions'),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await save(p.change(mode: 'smart', rules: {}));
  }

  @override
  Widget build(BuildContext context) {
    final p = policy;
    final known = _groups.values.expand((g) => g).map((r) => r.$1).toSet();
    final others =
        p?.rules.keys
            .where((k) => !known.contains(k) && !k.startsWith('service:') && !k.startsWith('read:service:'))
            .toList() ??
        [];
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Permissions'),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (p == null)
          loading
        else ...[
          Section(
            title: 'When should AGENT ask?',
            description: 'Applies to all chats. Changes save automatically.',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.medium,
              children: [
                if (p.mode == null)
                  TRText(
                    'Your previous settings are active. Unmatched actions: ${_labels[p.defaultDecision]}. Choosing a mode keeps your exceptions.',
                    color: TRTextColor.muted,
                  ),
                TRRadioGroup(
                  value: p.mode,
                  disabled: saving,
                  onValueChange: (v) {
                    if (v != p.mode) save(p.change(mode: v));
                  },
                  children: [
                    for (final (id, name, help) in _modes)
                      TRRadio(
                        value: id,
                        label: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          spacing: TRSpacing.extraSmall,
                          children: [
                            TRText(name, weight: TRTextWeight.medium),
                            TRText(help, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                          ],
                        ),
                      ),
                  ],
                ),
              ],
            ),
          ),
          Semantics(
            container: true,
            explicitChildNodes: true,
            child: TRCollapsible(
              trigger: Text(
                p.rules.isEmpty
                    ? 'Advanced permissions'
                    : 'Advanced permissions · ${p.rules.length} ${p.rules.length == 1 ? 'exception' : 'exceptions'}',
              ),
              content: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: TRSpacing.large,
                children: [
                  const TRText(
                    'Exceptions override the mode. Manage individual services in MCP services. Disabled features stay off.',
                    variant: TRTextVariant.bodySm,
                    color: TRTextColor.muted,
                  ),
                  for (final group in _groups.entries)
                    Section(
                      title: group.key,
                      child: Column(
                        children: [
                          for (final (i, (key, label)) in group.value.indexed) ...[
                            if (i > 0) const TRSeparator(),
                            rule(key, label),
                          ],
                        ],
                      ),
                    ),
                  if (others.isNotEmpty)
                    Section(
                      title: 'Previous exceptions',
                      child: Column(
                        children: [
                          for (final key in others)
                            rule(key, key.replaceAll('_', ' ').replaceAll('*', ' (all)').trim()),
                        ],
                      ),
                    ),
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TRButton(
                      appearance: TRAppearance.outline,
                      onPressed: saving ? null : _reset,
                      child: const Text('Reset permissions'),
                    ),
                  ),
                ],
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class ServicePermissions extends StatefulWidget {
  const ServicePermissions({super.key, required this.session, required this.server});
  final AppSession session;
  final McpServerInfo server;
  @override
  State<ServicePermissions> createState() => _ServicePermissionsState();
}

class _ServicePermissionsState extends State<ServicePermissions> with _PolicyEditor {
  @override
  AppSession get session => widget.session;
  @override
  void initState() {
    super.initState();
    loadPolicy();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.server;
    if (policy == null) return loading;
    final prefix = 'service:${s.id}:';
    final old = 'mcp__${s.name}__';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        rule(
          '$prefix*',
          'Service permission',
          legacy: '$old*',
          description: 'Individual actions override this setting.',
        ),
        for (final t in s.tools)
          rule(
            '$prefix${utf8.encode(t.name).map((v) => v.toRadixString(16).padLeft(2, '0')).join()}',
            t.name.replaceAll('_', ' '),
            legacy: '$old${t.name.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_')}',
            readOnly: t.readOnly,
            description: t.readOnly ? 'Reported as read-only' : t.description,
          ),
      ],
    );
  }
}
