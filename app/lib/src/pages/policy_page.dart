import '../command_lane.dart';
import '../action_roles.dart';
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
import '../loading.dart';
import '../text_roles.dart';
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
    ('smart', context.l10n.policySmart, context.l10n.policySmartDescription),
    ('auto', context.l10n.policyAllowAll, context.l10n.policyAllowAllDescription),
  ];
  @override
  Widget build(BuildContext context) {
    final choices = TRRadioGroup(
      value: value,
      disabled: disabled,
      onValueChange: onChanged,
      children: [
        for (final (id, name, help) in modes(context))
          TRRadio(
            value: id,
            label: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: TRLayoutGap.caption,
              children: [
                TRText(name, weight: TRTextWeight.medium),
                AppText.support(help),
              ],
            ),
          ),
      ],
    );
    final form = TRSettingsForm(children: [choices]);
    return value == null ? LoadingRegion(child: form) : form;
  }
}

class PolicySettings extends StatefulWidget {
  const PolicySettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<PolicySettings> createState() => _PolicySettingsState();
}

Map<String, List<(String, String)>> permissionGroups(BuildContext context) => {
  context.l10n.policyFilesWorkspaces: [
    ('env_exec', context.l10n.policyRunCommands),
    ('env_write_file', context.l10n.policyCreateOrReplaceFiles),
    ('env_read_file', context.l10n.policyReadFiles),
    ('env_list_dir', context.l10n.policyBrowseFolders),
    ('file_list', context.l10n.activityFindSharedFiles),
    ('file_read', context.l10n.activityReadASharedFile),
    ('file_send', context.l10n.activitySaveASharedFile),
    ('file_copy', context.l10n.filesCopy),
    ('capsule_list', context.l10n.activityInstalledCapsules),
    ('capsule_save', context.l10n.activitySaveCapsule),
    ('capsule_create', '${context.l10n.commonCapsule} · ${context.l10n.environmentsCreate}'),
    ('capsule_info', '${context.l10n.commonCapsule} · ${context.l10n.chatView}'),
    ('capsule_read', '${context.l10n.commonCapsule} · ${context.l10n.requestReadFile}'),
    ('capsule_write', '${context.l10n.commonCapsule} · ${context.l10n.policyCreateOrReplaceFiles}'),
    ('capsule_edit', context.l10n.activityEditCapsule),
    ('capsule_delete_file', '${context.l10n.commonCapsule} · ${context.l10n.skillsRemoveFile}'),
    ('capsule_validate', context.l10n.activityTestCapsule),
    ('capsule__*', context.l10n.capsuleTools),
    ('runtime_run', context.l10n.activityRunCode),
    ('dry_run', context.l10n.activityTestCode),
  ],
  context.l10n.subagentTitle: [
    ('subagent_run', context.l10n.profileRun),
    ('subagent_spawn', context.l10n.profileSpawn),
  ],
  context.l10n.notesTitle: [
    ('notes_search', context.l10n.activitySearchNotes),
    ('notes_read', context.l10n.policyNotesRead),
    ('notes_write', context.l10n.policyNotesWrite),
  ],
  context.l10n.customInstructions: [
    ('instructions_read', context.l10n.activityReadInstructions),
    ('instructions_write', context.l10n.activityEditInstructions),
  ],
  context.l10n.searchChats: [
    ('chats_search', context.l10n.activitySearchChats),
    ('chats_read', context.l10n.activityReadChat),
  ],
  context.l10n.policyWebDevices: [
    ('fetch', context.l10n.activityContactAWebsite),
    ('browser_*', context.l10n.policyUseTheBrowser),
    ('device_*', context.l10n.policyUseFeaturesSharedByMyDevices),
    ('mcp__*', context.l10n.policyUseConnectedServices),
    ('env_service:*', context.l10n.localMcp),
  ],
  context.l10n.policySkillsConnections: [
    ('skill_write', context.l10n.policyCreateOrUpdateSkills),
    ('skill_edit', context.l10n.policyEditSkillText),
    ('skill_move', context.l10n.policyMoveSkillFile),
    ('skill_delete', context.l10n.policyDeleteSkills),
    ('mcp_add', context.l10n.policyAddAService),
  ],
};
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

  Widget _selector(String key, {bool readOnly = false, String? label}) {
    final p = policy!;
    final remembered = 'read:$key';
    final value = p.rules[key] ?? (readOnly ? p.rules[remembered] : null) ?? 'inherit';
    return TRSelect<String>.controlled(
      inlineValue: label != null,
      presentation: TRSelectPresentation.adaptive(context),
      enabled: !commandBusy,
      label: label,
      items: [
        TRSelectItem(value: 'inherit', label: context.l10n.policyUseDefault),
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

  Widget _setting(String key, String label) => _selector(key, label: label);

  Widget rule(String key, String label, {String? description, bool readOnly = false}) {
    final select = _selector(key, readOnly: readOnly);
    return _ruleLayout(
      Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [TRText(label), if (description != null) AppText.support(description)],
      ),
      Semantics(label: label, child: select),
    );
  }

  Widget _ruleLayout(Widget text, Widget control) => LayoutBuilder(
    builder: (context, c) {
      if (c.maxWidth < TRMeasurements.inlinePanelWidth) {
        return TRFlowColumn.related(mainAxisSize: MainAxisSize.max, children: [text, control]);
      }
      return Row(
        spacing: TRLayoutGap.group,
        children: [
          Expanded(child: text),
          SizedBox(width: TRMeasurements.measureMd, child: control),
        ],
      );
    },
  );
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
    final groups = permissionGroups(context);
    final known = groups.values.expand((g) => g).map((r) => r.$1).toSet();
    final others =
        p?.rules.keys
            .where((k) => !known.contains(k) && !k.startsWith('service:') && !k.startsWith('read:service:'))
            .toList() ??
        [];
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.policy),
      children: [
        if (error != null) loadError,
        if (p != null || error == null) ...[
          Section(
            title: context.l10n.policyWhenShouldUnumAsk,
            description: context.l10n.policyAppliesToAllChatsChangesSaveAutomatically,
            child: PermissionModePicker(
              value: p?.mode,
              disabled: p == null || commandBusy,
              onChanged: (v) {
                if (p != null && v != p.mode) save(p.change(mode: v));
              },
            ),
          ),
          if (p == null)
            const LoadingRegion(
              child: TRSettingsForm(children: [TRDisclosureRow.placeholder(label: LoadingLine(.45))]),
            )
          else
            TRSettingsForm(
              children: [
                TRDisclosureRow(
                  label: Text(context.l10n.policyAdvancedPermissions),
                  description: p.rules.isEmpty
                      ? null
                      : Text(context.l10n.policyExceptionCount(p.rules.length)),
                  content: TRFlowColumn.sections(
                    mainAxisSize: MainAxisSize.max,
                    children: [
                      AppText.support(context.l10n.policyExceptionsDescription),
                      TRFlowColumn.pageGroups(
                        children: [
                          for (final group in groups.entries)
                            Section(
                              title: group.key,
                              child: TRDividedRows(
                                children: [for (final (key, label) in group.value) _setting(key, label)],
                              ),
                            ),
                          if (others.isNotEmpty)
                            Section(
                              title: context.l10n.policyPreviousExceptions,
                              child: TRDividedRows(
                                children: [
                                  for (final key in others)
                                    _setting(
                                      key,
                                      key.replaceAll('_', ' ').replaceAll('*', context.l10n.policyAll).trim(),
                                    ),
                                ],
                              ),
                            ),
                        ],
                      ),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: TRButton(
                          appearance: AppAction.editorRemoval,
                          intent: AppAction.destructive,
                          multiline: true,
                          onPressed: commandBusy || (p.mode == 'auto' && p.rules.isEmpty) ? null : _reset,
                          child: Text(context.l10n.policyResetAction),
                        ),
                      ),
                    ],
                  ),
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
    if (policy == null) {
      if (error != null) return loadError;
      return LoadingRegion(
        child: TRDividedRows(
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
    return TRDividedRows(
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
            description: t.readOnly ? context.l10n.policyReportedAsReadOnly : t.description,
          ),
      ],
    );
  }
}
