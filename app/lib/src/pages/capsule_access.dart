part of 'capsules_page.dart';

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
  final PodSummary item;
  final CapsuleAccess access;
  final List<SecretInfo> secrets;
  final List<EnvInfo> envs;
  final List<BrowserProfile> profiles;
  @override
  State<_CapsuleAccessEditor> createState() => _CapsuleAccessEditorState();
}

class _CapsuleAccessEditorState extends State<_CapsuleAccessEditor> {
  late final secrets = {for (final secret in widget.secrets) secret.id: secret};

  Future<void> account(CapsuleCredential credential, {SecretInfo? existing}) async {
    final result = existing == null
        ? await showVaultEditor(context, widget.session, credential: credential)
        : await showVaultDetails(context, widget.session, existing, allowDelete: false);
    if (!mounted || result == null) return;
    setState(() {
      secrets[result.id] = result;
      if (credential.matches(result)) credential.id = result.id;
    });
  }

  late final initial = jsonEncode(widget.access);
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final access = widget.access;
    final changed = initial != jsonEncode(access);
    final presentation = TRSelectPresentation.adaptive(context);
    Widget decision(String group, Map<String, CapsuleDecision> rules, String scope) =>
        TRSelect<CapsuleDecision>.controlled(
          key: ValueKey('$group:$scope'),
          label: group,
          helperText: scope,
          inlineValue: true,
          presentation: presentation,
          value: rules[scope],
          items: [
            TRSelectItem(value: CapsuleDecision.allow, label: l.permAllow),
            TRSelectItem(value: CapsuleDecision.ask, label: l.permAsk),
            TRSelectItem(value: CapsuleDecision.deny, label: l.permDeny),
          ],
          onValueChange: (value) {
            if (value != null) setState(() => rules[scope] = value);
          },
        );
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
          credential.title,
          '${credential.kind} · ${credential.origin}',
          if (choices.isEmpty) l.capsuleAccessNoMatch,
        ],
        ?id,
      ];
      return TRSelect<String>.controlled(
        key: ValueKey('$group:$alias'),
        label: '$group · $alias',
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
          if (value != null) setState(() => update(value.isEmpty ? null : value));
        },
      );
    }

    List<Widget> accountPicker(String alias, CapsuleCredential credential) {
      final matches = {for (final secret in secrets.values.where(credential.matches)) secret.id: secret};
      final selected = matches[credential.id];
      return [
        binding(
          l.settingsVault,
          alias,
          credential.id,
          {for (final secret in matches.values) secret.id: secret.name},
          (id) => credential.id = id,
          credential: credential,
        ),
        TRActionGroup(
          children: [
            TRButton(onPressed: () => account(credential), child: Text(l.capsuleAccountCreate)),
            if (selected != null)
              TRButton(
                appearance: AppAction.auxiliary,
                onPressed: () => account(credential, existing: selected),
                child: Text(l.capsuleAccountDetails),
              ),
            if (credential.id != null)
              TRButton(
                appearance: AppAction.auxiliary,
                onPressed: () => setState(() => credential.id = null),
                child: Text(l.capsuleAccountDisconnect),
              ),
          ],
        ),
      ];
    }

    final controls = <Widget>[
      if (access.credentials.isNotEmpty) ...[
        Text(l.capsuleAccessWarning),
        Text(l.capsuleAccountHint),
        for (final e in access.credentials.entries) ...accountPicker(e.key, e.value),
      ],
      if (!widget.accountsOnly) ...[
        for (final scope in access.tools.keys) decision(l.capsuleTools, access.tools, scope),
        for (final origin in access.network.keys) decision(l.sourceNetwork, access.network, origin),
        for (final e in access.environments.entries)
          binding(l.settingsEnvironments, e.key, e.value, {
            for (final env in widget.envs)
              if (env.enabled) env.name: env.displayName,
          }, (id) => access.environments[e.key] = id),
        for (final e in access.profiles.entries)
          binding(l.browserProfiles, e.key, e.value, {
            for (final p in widget.profiles) p.id: p.name,
          }, (id) => access.profiles[e.key] = id),
      ],
    ];
    return AppEditor(
      title: Text(widget.accountsOnly ? l.capsuleAccounts : l.capsulePermissions),
      changed: changed,
      content: TRSettingsForm(
        children: [
          Text('${widget.item.title} · ${l.capsuleVersion} ${widget.item.revision}'),
          if (controls.isEmpty) Text(widget.accountsOnly ? l.capsuleAccountsEmpty : l.capsuleAccessEmpty),
          ...controls,
        ],
      ),
      primaryAction: TRButton(
        intent: AppAction.commit,
        onPressed: changed ? () => Navigator.pop(context, true) : null,
        child: Text(l.commonSave),
      ),
    );
  }
}
