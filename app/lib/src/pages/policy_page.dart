import 'package:agent_app/src/l10n/localization.dart';

import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../loading.dart';
import '../widgets.dart';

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
    ('smart', context.l10n.policySmart, context.l10n.policyHandleRoutineWorkAutomaticallyAskBeforeDeleting),
    ('auto', context.l10n.policyAuto, context.l10n.policyRunAllowedActionsWithoutAskingEvenIf),
  ];
  @override
  Widget build(BuildContext context) {
    return TRRadioGroup(
      value: value,
      disabled: disabled,
      onValueChange: onChanged,
      children: [
        for (final (id, name, help) in modes(context))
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

// Both settings screens save the same versioned document. Never optimistically
// display a grant: a concurrent edit or failed write must leave the old value.
mixin _PolicyEditor<T extends StatefulWidget> on State<T> {
  Map<String, List<(String, String)>> get _groups => {
    context.l10n.policyFilesWorkspaces: [
      ('env_exec', context.l10n.policyRunCommands),
      ('env_write_file', context.l10n.policyCreateOrReplaceFiles),
      ('env_read_file', context.l10n.policyReadFiles),
      ('env_list_dir', context.l10n.policyBrowseFolders),
      ('files_list', context.l10n.activityFindSharedFiles),
      ('files_read', context.l10n.activityReadASharedFile),
      ('files_write', context.l10n.activitySaveASharedFile),
      ('app_list', context.l10n.activityInstalledApps),
      ('app_save', context.l10n.activitySaveApp),
      ('runtime_run', context.l10n.activityRunTheTask),
      ('dry_run', context.l10n.activityTryATestRun),
    ],
    context.l10n.notesTitle: [
      ('notes_search', context.l10n.activitySearchNotes),
      ('notes_read', context.l10n.policyNotesRead),
      ('notes_write', context.l10n.policyNotesWrite),
    ],
    context.l10n.policyWebDevices: [
      ('fetch', context.l10n.activityContactAWebsite),
      ('browser_*', context.l10n.policyUseTheBrowser),
      ('device_*', context.l10n.policyUseFeaturesSharedByMyDevices),
      ('mcp__*', context.l10n.policyUseConnectedServices),
    ],
    context.l10n.policySkillsConnections: [
      ('skill_write', context.l10n.policyCreateOrUpdateSkills),
      ('skill_install', context.l10n.policyInstallSkills),
      ('skill_delete', context.l10n.policyDeleteSkills),
      ('mcp_add', context.l10n.policyAddAService),
    ],
  };
  Map<String, String> get _labels => {
    'auto': context.l10n.policyAlwaysAllow,
    'ask': context.l10n.policyAskFirst,
    'deny': context.l10n.policyNeverAllow,
  };

  AppSession get session;
  ToolPolicy? policy;
  bool saving = false;
  String? error;
  Future<void> loadPolicy() async {
    if (error != null) setState(() => error = null);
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
        snack(context, context.l10n.policySaveFailed(e.message.toString()));
      }
    } finally {
      if (mounted) setState(() => saving = false);
    }
  }

  Widget loading(Widget child) => error == null
      ? LoadingRegion(child: child)
      : Column(
          children: [
            ErrorAlert(error!, title: context.l10n.policyCouldNotLoadPermissions),
            TRButton(
              appearance: TRAppearance.outline,
              onPressed: loadPolicy,
              child: Text(context.l10n.commonTryAgain),
            ),
          ],
        );

  Widget rule(String key, String label, {String? description, String? legacy, bool readOnly = false}) {
    final p = policy!;
    final remembered = 'read:$key';
    final value = p.rules[key] ?? (readOnly ? p.rules[remembered] : null) ?? p.rules[legacy] ?? 'inherit';
    final select = TRSelect<String>.controlled(
      enabled: !saving,
      items: [
        TRSelectItem(value: 'inherit', label: context.l10n.policyUseDefault),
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
    return _ruleLayout(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          TRText(label),
          if (description != null)
            TRText(description, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
        ],
      ),
      Semantics(label: label, child: select),
    );
  }

  Widget _ruleLayout(Widget text, Widget control) => Padding(
    padding: const EdgeInsets.symmetric(vertical: TRSpacing.small),
    child: LayoutBuilder(
      builder: (context, c) {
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

class _PolicySettingsState extends State<PolicySettings> with _PolicyEditor {
  @override
  AppSession get session => widget.session;
  @override
  void initState() {
    super.initState();
    loadPolicy();
  }

  Widget _modeLabel(String name, String help) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    spacing: TRSpacing.extraSmall,
    children: [
      TRText(name, weight: TRTextWeight.medium),
      TRText(help, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
    ],
  );

  Future<void> _reset() async {
    final p = policy!;
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text(context.l10n.policyResetPermissions),
        description: Text(context.l10n.policyResetToAuto),
        actions: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context, false),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.danger,
            onPressed: () => Navigator.pop(context, true),
            child: Text(context.l10n.policyResetAction),
          ),
        ],
      ),
    );
    if (ok == true && mounted) await save(p.change(mode: 'auto', rules: {}));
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
        title: Text(context.l10n.settingsPolicy),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (p == null && error != null)
          loading(const SizedBox.shrink())
        else ...[
          Section(
            title: context.l10n.policyWhenShouldAGENTAsk,
            description: context.l10n.policyAppliesToAllChatsChangesSaveAutomatically,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              spacing: TRSpacing.medium,
              children: [
                if (p != null && p.mode == null)
                  TRText(
                    context.l10n.policyLegacyMode(_labels[p.defaultDecision].toString()),
                    color: TRTextColor.muted,
                  ),
                if (p == null)
                  LoadingRegion(
                    child: Column(
                      spacing: TRSpacing.medium,
                      children: [
                        for (final (_, name, help) in PermissionModePicker.modes(context))
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            spacing: TRSpacing.small,
                            children: [
                              const SizedBox.square(
                                dimension: TRSpacing.large,
                                child: TRSkeleton(shape: TRSkeletonShape.circle),
                              ),
                              Expanded(child: _modeLabel(name, help)),
                            ],
                          ),
                      ],
                    ),
                  )
                else
                  PermissionModePicker(
                    value: p.mode,
                    disabled: saving,
                    onChanged: (v) {
                      if (v != p.mode) save(p.change(mode: v));
                    },
                  ),
              ],
            ),
          ),
          if (p != null)
            Semantics(
              container: true,
              explicitChildNodes: true,
              child: TRCollapsible(
                trigger: Text(
                  p.rules.isEmpty
                      ? context.l10n.policyAdvancedPermissions
                      : context.l10n.policyExceptionCount(p.rules.length),
                ),
                content: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: TRSpacing.large,
                  children: [
                    TRText(
                      context.l10n.policyExceptionsOverrideTheModeManageIndividualServices,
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
                        title: context.l10n.policyPreviousExceptions,
                        child: Column(
                          children: [
                            for (final key in others)
                              rule(
                                key,
                                key.replaceAll('_', ' ').replaceAll('*', context.l10n.policyAll).trim(),
                              ),
                          ],
                        ),
                      ),
                    Align(
                      alignment: AlignmentDirectional.centerStart,
                      child: TRButton(
                        appearance: TRAppearance.outline,
                        onPressed: saving ? null : _reset,
                        child: Text(context.l10n.policyResetAction),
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
    if (policy == null) {
      return loading(
        Column(
          children: [
            for (final name in [
              context.l10n.policyServicePermission,
              ...s.tools.map((t) => t.name.replaceAll('_', ' ')),
            ])
              _ruleLayout(
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [TRText(name), const LoadingLine(.72)],
                ),
                const LoadingField(),
              ),
          ],
        ),
      );
    }
    final prefix = 'service:${s.id}:';
    final old = 'mcp__${s.name}__';
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        rule(
          '$prefix*',
          context.l10n.policyServicePermission,
          legacy: '$old*',
          description: context.l10n.policyIndividualActionsOverrideThisSetting,
        ),
        for (final t in s.tools)
          rule(
            '$prefix${utf8.encode(t.name).map((v) => v.toRadixString(16).padLeft(2, '0')).join()}',
            t.name.replaceAll('_', ' '),
            legacy: '$old${t.name.replaceAll(RegExp('[^a-zA-Z0-9_-]'), '_')}',
            readOnly: t.readOnly,
            description: t.readOnly ? context.l10n.policyReportedAsReadOnly : t.description,
          ),
      ],
    );
  }
}
