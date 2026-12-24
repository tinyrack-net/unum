import '../command_lane.dart';
import 'agent_permissions.dart';
import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:unum_app/src/l10n/localization.dart';

import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../text_roles.dart';

class PermissionModePicker extends StatelessWidget {
  const PermissionModePicker({
    required this.value,
    required this.disabled,
    required this.onChanged,
    super.key,
  });
  final String? value;
  final bool disabled;
  final ValueChanged<String> onChanged;
  static List<(String, String, String)> modes(BuildContext context) => [
    ('ask', context.l10n.policyAsk, context.l10n.policyCheckWithMeBeforeMakingChangesReading),
    ('smart', context.l10n.policySmart, context.l10n.policySmartDescription),
    ('auto', context.l10n.policyAllowAll, context.l10n.policyAllowAllDescription),
  ];
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return TRSettingsForm(
      children: [
        if (value == null)
          TRSelect<String>.loading(label: l.policyModeLabel, inlineValue: true, loadingLabel: l.demoLoading)
        else
          TRSelect<String>.controlled(
            label: l.policyModeLabel,
            inlineValue: true,
            presentation: TRSelectPresentation.adaptive(context),
            value: value,
            enabled: !disabled,
            items: [
              for (final (id, name, help) in modes(context))
                TRSelectItem(value: id, label: name, description: help),
            ],
            onValueChange: (next) {
              if (next != null && next != value && !disabled) onChanged(next);
            },
          ),
      ],
    );
  }
}

class PolicySettings extends StatefulWidget {
  const PolicySettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<PolicySettings> createState() => _PolicySettingsState();
}

String serviceToolKey(String prefix, String name) =>
    '$prefix${utf8.encode(name).map((v) => v.toRadixString(16).padLeft(2, '0')).join()}';

// Both settings screens save the same versioned document. Never optimistically
// display a grant: a concurrent edit or failed write must leave the old value.
mixin _PolicyEditor<T extends StatefulWidget> on State<T>, CommandLane<T>, LiveResources<T> {
  Map<String, String> get _labels => {
    'auto': context.l10n.policyAlwaysAllow,
    'ask': context.l10n.policyAskFirst,
    'deny': context.l10n.policyNeverAllow,
  };

  AppSession get session;
  ToolPolicy? policy;
  int _generation = 0;
  String? error;
  @override
  void initState() {
    super.initState();
    watchResources(session, {'policy'}, () async {
      if (commandBusy || _loading) throw const RetryResource();
      await loadPolicy();
      if (error != null) throw const RetryResource();
    });
    loadPolicy();
  }

  bool _loading = false;
  Future<void> loadPolicy() async {
    if (_loading || commandBusy) return;
    _loading = true;
    policy ??= session.queries.peek(Queries.policy);
    if (error != null) setState(() => error = null);
    final generation = _generation;
    try {
      final p = await session.queries.fetch(Queries.policy);
      if (mounted && generation == _generation) {
        setState(() {
          policy = p;
          error = null;
        });
      }
    } on ApiException catch (e) {
      if (!mounted || generation != _generation) return;
      if (e.unauthorized) {
        await session.unauthorized();
        return;
      }
      setState(() => error = e.message);
    } finally {
      _loading = false;
    }
  }

  Future<void> save(ToolPolicy next) => runCommand(() async {
    final queries = session.queries;
    try {
      final saved = await session.api.savePolicy(next);
      queries.invalidate([Queries.policy]);
      if (mounted) {
        setState(() {
          policy = saved;
          error = null;
        });
      }
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await session.unauthorized();
      } else if (mounted) {
        TRToast.show(
          context,
          message: context.l10n.policySaveFailed(e.message.toString()),
          variant: TRStatusVariant.danger,
        );
      }
    }
  }, onStart: () => _generation++);

  Widget get loadError =>
      SettingsErrorState(error!, title: context.l10n.policyCouldNotLoadPermissions, retry: loadPolicy);

  Widget rule(String key, String label, {String? description, String? detail, bool readOnly = false}) {
    final p = policy;
    if (p == null) {
      return TRSelect<String>.loading(
        label: label,
        inlineValue: true,
        helperText: description,
        loadingLabel: context.l10n.demoLoading,
      );
    }
    final remembered = 'read:$key';
    final value = p.rules[key] ?? (readOnly ? p.rules[remembered] : null) ?? 'inherit';
    return TRSelect<String>.controlled(
      inlineValue: true,
      helperText: description,
      presentation: TRSelectPresentation.adaptive(context),
      enabled: !commandBusy,
      label: label,
      items: [
        TRSelectItem(value: 'inherit', label: context.l10n.policyUseDefault, description: detail),
        for (final item in _labels.entries) TRSelectItem(value: item.key, label: item.value),
      ],
      value: value,
      onValueChange: (v) {
        if (v == null || commandBusy || v == value) return;
        final rules = {...p.rules}
          ..remove(key)
          ..remove(remembered);
        if (v != 'inherit') rules[key] = v;
        save(p.change(rules: rules));
      },
    );
  }
}

class _PolicySettingsState extends State<PolicySettings> with CommandLane, LiveResources, _PolicyEditor {
  @override
  AppSession get session => widget.session;

  Future<void> _reset() async {
    final p = policy!;
    final ok = await confirmSettingsDanger(
      context,
      title: context.l10n.policyResetPermissions,
      action: context.l10n.policyResetConfirm,
      description: context.l10n.policyResetToAllowAll,
    );
    if (ok == true && mounted && identical(p, policy)) await save(p.change(mode: 'auto', rules: {}));
  }

  @override
  Widget build(BuildContext context) {
    final p = policy;
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.policy),
      children: [
        if (error != null) loadError,
        if (p != null || error == null) ...[
          TRFlowColumn.related(
            children: [
              PermissionModePicker(
                value: p?.mode,
                disabled: p == null || commandBusy,
                onChanged: (v) {
                  if (p != null && identical(p, policy) && v != p.mode) save(p.change(mode: v));
                },
              ),
              if (p?.mode == 'auto') AppText.support(context.l10n.policyExceptionsDescription),
            ],
          ),
          PermissionLinks(
            session: session,
            policy: p,
            disabled: p == null || commandBusy,
            onSaved: (value) {
              if (mounted) {
                setState(() {
                  _generation++;
                  policy = value;
                  error = null;
                });
              }
            },
          ),
          if (p != null && (p.mode != 'auto' || p.rules.isNotEmpty))
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  label: AppText.dangerAction(context.l10n.policyResetAction),
                  disclosure: false,
                  onPressed: commandBusy ? null : _reset,
                ),
              ],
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

class _ServicePermissionsState extends State<ServicePermissions>
    with CommandLane, LiveResources, _PolicyEditor {
  @override
  AppSession get session => widget.session;

  @override
  Widget build(BuildContext context) {
    final s = widget.server;
    final prefix = 'service:${s.id}:';
    return TRSettingsGroup(
      children: [
        TRDisclosureRow(
          label: Text(context.l10n.settingsPolicy),
          content: policy == null && error != null
              ? loadError
              : TRDividedRows(
                  children: [
                    if (error != null) loadError,
                    rule(
                      '$prefix*',
                      context.l10n.policyServicePermission,
                      description: context.l10n.policyServiceRulesDescription,
                    ),
                    for (final t in s.tools)
                      rule(
                        serviceToolKey(prefix, t.name),
                        t.name.replaceAll('_', ' '),
                        readOnly: t.readOnly,
                        description: t.readOnly ? context.l10n.policyReportedAsReadOnly : null,
                        detail: t.description,
                      ),
                  ],
                ),
        ),
      ],
    );
  }
}
