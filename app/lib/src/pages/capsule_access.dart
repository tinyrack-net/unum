part of 'capsules_page.dart';

/// True after a successful write, false after a conflict, null on cancellation.
Future<bool?> showCapsuleAccessEditor(
  BuildContext context,
  AppSession session,
  CapsuleSummary item,
  CapsuleAccess access,
  List<SecretInfo> secrets,
  List<EnvInfo> envs,
  List<BrowserProfile> profiles, {
  required bool accountsOnly,
}) => Navigator.of(context).push<bool>(
  MaterialPageRoute(
    builder: (_) => TRSurface.page(
      child: SafeArea(
        child: _CapsuleAccessEditor(
          session,
          item,
          access,
          secrets,
          envs,
          profiles,
          accountsOnly: accountsOnly,
        ),
      ),
    ),
  ),
);

class _CapsuleAccessEditor extends StatefulWidget {
  const _CapsuleAccessEditor(
    this.session,
    this.item,
    this.access,
    this.secrets,
    this.envs,
    this.profiles, {
    required this.accountsOnly,
  });
  final AppSession session;
  final bool accountsOnly;
  final CapsuleSummary item;
  final CapsuleAccess access;
  final List<SecretInfo> secrets;
  final List<EnvInfo> envs;
  final List<BrowserProfile> profiles;
  @override
  State<_CapsuleAccessEditor> createState() => _CapsuleAccessEditorState();
}

class _CapsuleAccessEditorState extends State<_CapsuleAccessEditor>
    with CommandLane, SettingsAsyncAction, SettingsEditorController {
  @override
  AppSession get actionSession => widget.session;
  @override
  bool get saving => busy;
  late final initial = jsonEncode(widget.access);
  late final access = CapsuleAccess.fromJson(jsonDecode(initial));
  @override
  bool get dirty => initial != jsonEncode(access);
  bool conflict = false;
  bool get valid => !conflict && access.sourceRevision == widget.item.revision;
  bool get editable => mounted && !busy && valid;

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.permissions);
  }

  void save() {
    if (!editable || !dirty || ModalRoute.isCurrentOf(context) != true) return;
    run(() async {
      try {
        await widget.session.api.saveCapsuleAccess(widget.item.id, access);
      } on ApiException catch (e) {
        if (e.status != 409) rethrow;
        if (mounted) {
          conflict = true;
          error = context.l10n.capsuleChanged;
        }
        return;
      }
      if (mounted) {
        releaseDraft();
        Navigator.pop(context, true);
      }
    });
  }

  late final secrets = {for (final secret in widget.secrets) secret.id: secret};

  Future<void> account(CapsuleCredential credential, {SecretInfo? existing}) async {
    if (!editable) return;
    final result = existing == null
        ? await showVaultEditor(context, widget.session, credential: credential)
        : await showVaultDetails(context, widget.session, existing, allowDelete: false);
    if (!mounted || result == null) return;
    setState(() {
      secrets[result.id] = result;
      if (credential.matches(result)) credential.bind(result.id);
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final presentation = TRSelectPresentation.adaptive(context);
    final labels = {
      CapsuleDecision.inherit: l.capsuleAccessInheritGlobal,
      CapsuleDecision.allow: l.permAllow,
      CapsuleDecision.ask: l.permAsk,
      CapsuleDecision.deny: l.permDeny,
    };
    Widget decisions(String group, Map<String, CapsuleDecision> rules) {
      final inherited = rules.values.where((value) => value == CapsuleDecision.inherit).length;
      return Section(
        description: l.capsuleAccessRuleSummary(inherited, rules.length - inherited),
        title: group,
        trailing: rules.length < 2
            ? null
            : TRMenu(
                key: ValueKey('all:$group'),
                trigger: Text(l.capsuleAccessApplyAll),
                menuChildren: [
                  for (final entry in labels.entries)
                    TRMenuItem(
                      onPressed: () {
                        if (editable) setState(() => rules.updateAll((_, _) => entry.key));
                      },
                      child: Text(entry.value),
                    ),
                ],
              ),
        child: TRSettingsForm(
          children: [
            for (final scope in rules.keys)
              TRSelect<CapsuleDecision>.controlled(
                key: ValueKey('$group:$scope'),
                label: scope,
                inlineValue: true,
                presentation: presentation,
                enabled: editable,
                value: rules[scope],
                items: [
                  for (final entry in labels.entries) TRSelectItem(value: entry.key, label: entry.value),
                ],
                onValueChange: (value) {
                  if (value != null && editable) setState(() => rules[scope] = value);
                },
              ),
          ],
        ),
      );
    }

    Widget binding(
      String group,
      String alias,
      String? id,
      Map<String, String> choices,
      ValueChanged<String?> update, {
      CapsuleCredential? credential,
    }) {
      final details = [
        if (credential != null) ...[
          [credential.kind, ...credential.fields, ...credential.origins].join(' · '),
          if (id != null) l.capsuleBoundOrigins,
          if (choices.isEmpty) l.capsuleAccessNoMatch,
        ],
        if (id != null && id != choices[id]) id,
      ];
      return TRSelect<String>.controlled(
        key: ValueKey('$group:$alias'),
        label: credential == null ? alias : group,
        inlineValue: true,
        enabled: editable,
        helperText: details.isEmpty ? null : details.join('\n'),
        presentation: presentation,
        value: id ?? '',
        items: [
          TRSelectItem(value: '', label: l.capsuleAccessUnbound),
          if (id != null && !choices.containsKey(id))
            TRSelectItem(value: id, label: l.capsuleAccessUnavailable, description: id, enabled: false),
          for (final e in choices.entries) TRSelectItem(value: e.key, label: e.value, description: e.key),
        ],
        onValueChange: (value) {
          if (value != null && editable) setState(() => update(value.isEmpty ? null : value));
        },
      );
    }

    Widget accountPicker(String alias, CapsuleCredential credential) {
      final matches = {for (final secret in credential.choices(secrets.values)) secret.id: secret};
      final selected = matches[credential.id];
      return Section(
        title: credential.title == alias ? alias : '${credential.title} · $alias',
        trailing: TRMenu.icon(
          label: l.commonOptions(alias),
          icon: const Icon(LucideIcons.ellipsis),
          menuChildren: [
            TRMenuItem(onPressed: () => account(credential), child: Text(l.capsuleAccountCreate)),
            if (selected != null)
              TRMenuItem(
                onPressed: () => account(credential, existing: selected),
                child: Text(l.capsuleAccountDetails),
              ),
            if (credential.id != null)
              TRMenuItem(
                onPressed: () {
                  if (editable) setState(() => credential.bind(null));
                },
                child: Text(l.capsuleAccountDisconnect),
              ),
          ],
        ),
        child: TRSettingsForm(
          children: [
            binding(
              l.settingsVault,
              alias,
              credential.id,
              {for (final secret in matches.values) secret.id: secret.name},
              credential.bind,
              credential: credential,
            ),
            if (selected != null)
              for (final origin in access.network.keys)
                if (origin.startsWith('https://') || origin.startsWith('tls://'))
                  TRNavigationRow.staticContent(
                    label: Text(origin),
                    trailing: TRSwitch(
                      checked: credential.boundOrigins.contains(origin),
                      semanticLabel: origin,
                      onCheckedChange: (enabled) {
                        if (!editable) return;
                        setState(() {
                          credential.boundOrigins.remove(origin);
                          if (enabled) credential.boundOrigins.add(origin);
                        });
                      },
                    ),
                  ),
          ],
        ),
      );
    }

    Widget bindings(String title, Map<String, String?> slots, Map<String, String> choices) => Section.list(
      title: title,
      children: [
        for (final alias in slots.keys)
          binding(title, alias, slots[alias], choices, (id) => slots[alias] = id),
      ],
    );
    final showRules = !widget.accountsOnly && (access.tools.isNotEmpty || access.network.isNotEmpty);
    final showBindings =
        !widget.accountsOnly && (access.environments.isNotEmpty || access.profiles.isNotEmpty);
    final controls = <Widget>[
      if (showRules) ...[
        if (access.tools.isNotEmpty) decisions(l.capsuleTools, access.tools),
        if (access.network.isNotEmpty) decisions(l.sourceNetwork, access.network),
      ],
      if (showBindings) ...[
        TRFlowColumn.related(
          children: [
            Semantics(header: true, child: AppText.paneTitle(l.capsuleAccessBindings)),
            AppText.support(l.capsuleAccessBindingsHint),
          ],
        ),
        if (access.environments.isNotEmpty)
          bindings(l.settingsEnvironments, access.environments, {
            for (final env in widget.envs)
              if (env.enabled) env.name: env.displayName,
          }),
        if (access.profiles.isNotEmpty)
          bindings(l.browserProfiles, access.profiles, {for (final p in widget.profiles) p.id: p.name}),
      ],
      if (access.credentials.isNotEmpty) ...[
        TRFlowColumn.related(
          children: [
            if (!widget.accountsOnly) Semantics(header: true, child: AppText.paneTitle(l.capsuleAccounts)),
            AppText.support(l.capsuleAccessWarning),
            AppText.support(l.capsuleAccountHint),
          ],
        ),
        for (final e in access.credentials.entries) accountPicker(e.key, e.value),
      ],
    ];
    return PopScope<bool>(
      canPop: !saving && !dirty,
      onPopInvokedWithResult: (popped, _) async {
        if (popped || saving) return;
        if (await confirmExit() && context.mounted && ModalRoute.isCurrentOf(context) == true) {
          Navigator.pop(context, conflict ? false : null);
        }
      },
      child: SettingsPage(
        leading: TRIconButton(
          appearance: AppAction.auxiliary,
          label: l.commonBack,
          icon: const Icon(LucideIcons.arrowLeft),
          onPressed: () => Navigator.of(context).maybePop(),
        ),
        heading: SettingsHeading.secondary(
          widget.accountsOnly ? l.capsuleAccounts : l.capsulePermissions,
          readingColumn: true,
        ),
        pattern: Editing(label: l.commonSave, dirty: dirty, valid: valid, busy: busy, save: save),
        error: valid ? error : l.capsuleChanged,
        children: [
          TRFlowColumn.related(
            children: [
              AppText.support('${widget.item.title} · ${l.capsuleVersion} ${widget.item.revision}'),
              if (showRules) AppText.support(l.capsuleAccessInheritHint),
            ],
          ),
          if (controls.isEmpty)
            SettingsEmptyState(widget.accountsOnly ? l.capsuleAccountsEmpty : l.capsuleAccessEmpty),
          for (final control in controls) IgnorePointer(ignoring: !editable, child: control),
        ],
      ),
    );
  }
}
