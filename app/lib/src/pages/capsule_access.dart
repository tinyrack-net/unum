part of 'capsules_page.dart';

class _CapsuleAccessEditor extends StatefulWidget {
  const _CapsuleAccessEditor(this.item, this.access, this.secrets, this.envs, this.profiles);
  final PodSummary item;
  final CapsuleAccess access;
  final List<SecretInfo> secrets;
  final List<EnvInfo> envs;
  final List<BrowserProfile> profiles;
  @override
  State<_CapsuleAccessEditor> createState() => _CapsuleAccessEditorState();
}

class _CapsuleAccessEditorState extends State<_CapsuleAccessEditor> {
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

    final controls = <Widget>[
      for (final scope in access.tools.keys) decision(l.capsuleTools, access.tools, scope),
      for (final origin in access.network.keys) decision(l.sourceNetwork, access.network, origin),
      if (access.credentials.isNotEmpty) Text(l.capsuleAccessWarning),
      for (final MapEntry(key: alias, value: credential) in access.credentials.entries)
        binding(
          l.settingsVault,
          alias,
          credential.id,
          {for (final s in widget.secrets.where(credential.matches)) s.id: s.name},
          (id) => credential.id = id,
          credential: credential,
        ),
      for (final e in access.environments.entries)
        binding(l.settingsEnvironments, e.key, e.value, {
          for (final env in widget.envs)
            if (env.enabled) env.name: env.displayName,
        }, (id) => access.environments[e.key] = id),
      for (final e in access.profiles.entries)
        binding(l.browserProfiles, e.key, e.value, {
          for (final p in widget.profiles) p.id: p.name,
        }, (id) => access.profiles[e.key] = id),
    ];
    return AppEditor(
      title: Text(l.capsulePermissions),
      changed: changed,
      content: TRSettingsForm(
        children: [
          Text('${widget.item.title} · ${l.capsuleVersion} ${widget.item.revision}'),
          if (controls.isEmpty) Text(l.capsuleAccessEmpty),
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
