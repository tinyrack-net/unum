import 'package:agent_app/src/l10n/localization.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../core_client.dart';
import '../widgets.dart';

class EnvironmentsPage extends StatefulWidget {
  const EnvironmentsPage({required this.config, required this.onUnauthorized, this.leading, super.key});

  final CoreConfig config;
  final VoidCallback onUnauthorized;
  final Widget? leading;

  @override
  State<EnvironmentsPage> createState() => _EnvironmentsPageState();
}

class _EnvironmentsPageState extends State<EnvironmentsPage> {
  late final CoreApi _api = CoreApi(widget.config);
  List<EnvInfo>? _envs;
  String? _error;
  String? _busy;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  void _toast(String message, {bool error = false}) {
    if (!mounted) return;
    setState(() => _error = error ? message : null);
    if (!error) {
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _refresh() async {
    try {
      final envs = await _api.envs();
      if (mounted) setState(() => _envs = envs);
    } on ApiException catch (e) {
      if (e.unauthorized) return widget.onUnauthorized();
      _toast(e.message, error: true);
    }
  }

  Future<void> _run(String env, Future<String> Function() action) async {
    setState(() {
      _busy = env;
      _error = null;
    });
    try {
      _toast(await action());
    } on ApiException catch (e) {
      if (e.unauthorized) return widget.onUnauthorized();
      _toast(e.message, error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
    await _refresh();
  }

  Future<void> _create() async {
    final runtimes = await _api.runtimes().catchError((_) => <String>[]);
    if (!mounted) return;
    final result = await showTRDialog<_NewEnv>(
      context: context,
      builder: (_) => _CreateDialog(runtimes: runtimes, existing: {...?_envs?.map((e) => e.name)}),
    );
    if (result == null) return;
    await _run(result.name, () async {
      final created = await _api.createEnv(
        name: result.name,
        provider: result.provider,
        runtime: result.runtime,
      );
      final token = created.pairingToken;
      if (token != null && mounted) {
        await showTRDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _PairingDialog(
            env: result.name,
            token: token,
            host: Uri.parse(CoreConfig.normalize(widget.config.baseUrl)).host,
          ),
        );
      }
      return currentMessages.environmentCreated(result.name.toString());
    });
  }

  Future<void> _delete(EnvInfo env) async {
    final ok = await showTRDialog<bool>(
      context: context,
      builder: (context) => TRDialog(
        title: Text(context.l10n.commonDeletePrompt(env.name.toString())),
        description: Text(
          env.provider == 'node'
              ? context.l10n.environmentsTheComputerWillBeDisconnectedFilesOn
              : context.l10n.environmentsTheSandboxItsWorkspaceFilesAndAll,
        ),
        actions: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: TRSpacing.small,
          children: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: Text(context.l10n.commonCancel),
            ),
            TRButton(
              intent: TRIntent.danger,
              onPressed: () => Navigator.pop(context, true),
              child: Text(context.l10n.commonDelete),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    await _run(env.name, () async {
      await _api.deleteEnv(env.name);
      return currentMessages.environmentDeleted(env.name.toString());
    });
  }

  @override
  Widget build(BuildContext context) {
    final envs = _envs;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.settingsEnvironments),
        contentMaxWidth: pageMaxWidth,
        actions: [
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: context.l10n.environmentsRefresh,
            icon: const Icon(LucideIcons.refreshCw),
            onPressed: _refresh,
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: _create,
            leading: const Icon(LucideIcons.plus),
            child: Text(context.l10n.environmentsAdd),
          ),
        ],
      ),
      children: [
        TRText(context.l10n.environmentsPlacesWhereTheAgentRunsCodeSandboxes, color: TRTextColor.muted),
        if (_error != null) ErrorAlert(_error!),
        if (envs == null)
          const Padding(
            padding: EdgeInsets.all(TRSpacing.twoExtraLarge),
            child: Center(child: TRSpinner()),
          )
        else if (envs.isEmpty)
          _Empty(onAdd: _create)
        else
          for (final env in envs)
            _EnvCard(
              env: env,
              busy: _busy == env.name,
              onRepair: (level, label) => _run(env.name, () => _api.repairEnv(env.name, level)),
              onDelete: () => _delete(env),
            ),
      ],
    );
  }
}

class _Empty extends StatelessWidget {
  const _Empty({required this.onAdd});

  final VoidCallback onAdd;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Container(
      padding: const EdgeInsets.all(TRSpacing.twoExtraLarge),
      decoration: BoxDecoration(
        border: Border.all(color: colors.border),
        borderRadius: const BorderRadius.all(TRRadii.large),
      ),
      child: Column(
        spacing: TRSpacing.medium,
        children: [
          Icon(LucideIcons.server, size: 28, color: colors.textMuted),
          TRText(context.l10n.environmentsNoEnvironmentsYet, variant: TRTextVariant.headingSm),
          TRText(
            context.l10n.environmentsAddASandboxSoTheAgentHas,
            color: TRTextColor.muted,
            align: TRTextAlign.center,
          ),
          TRButton(
            onPressed: onAdd,
            leading: const Icon(LucideIcons.plus),
            child: Text(context.l10n.environmentsAddEnvironment),
          ),
        ],
      ),
    );
  }
}

class _EnvCard extends StatelessWidget {
  const _EnvCard({required this.env, required this.busy, required this.onRepair, required this.onDelete});

  final EnvInfo env;
  final bool busy;
  final void Function(String level, String label) onRepair;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final isNode = env.provider == 'node';
    final (stateColor, stateLabel) = switch (env.state) {
      'connected' => (colors.successForeground, context.l10n.environmentsOnline),
      'starting' => (colors.warningForeground, context.l10n.environmentsStarting),
      'repairing' => (colors.warningForeground, context.l10n.environmentsRepairing),
      _ => (colors.dangerForeground, context.l10n.environmentsOffline),
    };
    final meta = <String>[
      isNode
          ? context.l10n.environmentsComputer
          : context.l10n.environmentSandboxRuntime(env.runtime ?? 'docker'),
      if (env.hostname != null && isNode) env.hostname!,
      if (env.mode == 'read_only')
        context.l10n.environmentsReadOnly
      else if (isNode)
        context.l10n.environmentsReadWrite,
    ];
    return TRCard(
      padding: TRCardPadding.lg,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          Row(
            spacing: TRSpacing.medium,
            children: [
              Container(
                width: 40,
                height: 40,
                decoration: BoxDecoration(
                  color: colors.surfaceMuted,
                  borderRadius: const BorderRadius.all(TRRadii.large),
                ),
                child: Icon(isNode ? LucideIcons.laptop : LucideIcons.box, size: 20, color: colors.text),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: TRSpacing.extraSmall,
                  children: [
                    Row(
                      spacing: TRSpacing.small,
                      children: [
                        Flexible(child: TRText(env.name, variant: TRTextVariant.headingSm, truncate: true)),
                        _StatusDot(color: stateColor, label: stateLabel),
                      ],
                    ),
                    TRText(meta.join('  ·  '), variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                  ],
                ),
              ),
              if (busy)
                const TRSpinner()
              else
                TRMenu.icon(
                  icon: const Icon(LucideIcons.ellipsis),
                  label: context.l10n.environmentActions(env.name.toString()),
                  menuChildren: [
                    if (!isNode) ...[
                      TRMenuItem(
                        leadingIcon: const Icon(LucideIcons.rotateCcw),
                        onPressed: () => onRepair('restart', context.l10n.environmentsRestart),
                        child: Text(context.l10n.environmentsRestart),
                      ),
                      if (env.snapshots.isNotEmpty)
                        TRMenuItem(
                          leadingIcon: const Icon(LucideIcons.history),
                          onPressed: () => onRepair('rollback', context.l10n.environmentsRollBack),
                          child: Text(context.l10n.environmentRollbackTarget(env.snapshots.last.toString())),
                        ),
                      TRMenuItem(
                        leadingIcon: const Icon(LucideIcons.hammer),
                        onPressed: () => onRepair('rebuild', context.l10n.environmentsRebuild),
                        child: Text(context.l10n.environmentsRebuildKeepsWorkspace),
                      ),
                      const TRMenuSeparator(),
                    ],
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.trash2),
                      onPressed: onDelete,
                      child: Text(context.l10n.commonDelete),
                    ),
                  ],
                ),
            ],
          ),
          if (env.roots.isNotEmpty || env.snapshots.isNotEmpty)
            Wrap(
              spacing: TRSpacing.small,
              runSpacing: TRSpacing.small,
              children: [
                for (final r in env.roots) _Chip(icon: LucideIcons.folder, label: r),
                for (final s in env.snapshots) _Chip(icon: LucideIcons.camera, label: s),
              ],
            ),
        ],
      ),
    );
  }
}

class _StatusDot extends StatelessWidget {
  const _StatusDot({required this.color, required this.label});

  final Color color;
  final String label;

  @override
  Widget build(BuildContext context) => Row(
    mainAxisSize: MainAxisSize.min,
    spacing: TRSpacing.extraSmall,
    children: [
      Container(
        width: 8,
        height: 8,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      TRText(label, variant: TRTextVariant.caption, color: TRTextColor.muted),
    ],
  );
}

class _Chip extends StatelessWidget {
  const _Chip({required this.icon, required this.label});

  final IconData icon;
  final String label;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: TRSpacing.small, vertical: TRSpacing.extraSmall),
      decoration: BoxDecoration(
        color: colors.surfaceMuted,
        borderRadius: const BorderRadius.all(TRRadii.medium),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: TRSpacing.extraSmall,
        children: [
          Icon(icon, size: 12, color: colors.textMuted),
          TRText(label, variant: TRTextVariant.caption),
        ],
      ),
    );
  }
}

class _NewEnv {
  const _NewEnv(this.name, this.provider, this.runtime);
  final String name;
  final String provider;
  final String? runtime;
}

class _CreateDialog extends StatefulWidget {
  const _CreateDialog({required this.runtimes, required this.existing});

  final List<String> runtimes;
  final Set<String> existing;

  @override
  State<_CreateDialog> createState() => _CreateDialogState();
}

class _CreateDialogState extends State<_CreateDialog> {
  final _name = TextEditingController();
  String _provider = 'docker';
  String? _runtime;
  String? _nameError;

  static final _valid = RegExp(r'^[a-z0-9][a-z0-9-]{0,39}$');

  @override
  void initState() {
    super.initState();
    var i = 1;
    while (widget.existing.contains('sandbox-$i')) {
      i++;
    }
    _name.text = 'sandbox-$i';
  }

  void _submit() {
    final name = _name.text.trim();
    final error = !_valid.hasMatch(name)
        ? context.l10n.environmentsUseLowercaseLettersDigitsAndMax
        : widget.existing.contains(name)
        ? context.l10n.environmentsAnEnvironmentWithThisNameAlreadyExists
        : null;
    if (error != null) {
      setState(() => _nameError = error);
      return;
    }
    Navigator.pop(context, _NewEnv(name, _provider, _provider == 'docker' ? _runtime : null));
  }

  @override
  Widget build(BuildContext context) {
    final runtimes = widget.runtimes.where((r) => !r.contains('.')).toList();
    return TRDialog(
      title: Text(context.l10n.environmentsAddEnvironment),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          Row(
            spacing: TRSpacing.small,
            children: [
              Expanded(
                child: _TypeOption(
                  icon: LucideIcons.box,
                  title: context.l10n.environmentsSandbox,
                  subtitle: context.l10n.environmentsIsolatedContainer,
                  selected: _provider == 'docker',
                  onTap: () => setState(() => _provider = 'docker'),
                ),
              ),
              Expanded(
                child: _TypeOption(
                  icon: LucideIcons.laptop,
                  title: context.l10n.environmentsComputer,
                  subtitle: context.l10n.environmentsYourOwnMachine,
                  selected: _provider == 'node',
                  onTap: () => setState(() => _provider = 'node'),
                ),
              ),
            ],
          ),
          TRTextField(
            label: context.l10n.commonName,
            controller: _name,
            errorText: _nameError,
            autofocus: true,
            onChanged: (_) => setState(() => _nameError = null),
            onSubmitted: (_) => _submit(),
          ),
          if (_provider == 'docker' && runtimes.length > 1)
            TRSelect<String>(
              label: context.l10n.environmentsRuntime,
              placeholder: context.l10n.environmentsServerDefault,
              helperText: context.l10n.environmentsRunscGVisorGivesStrongerIsolationWhenInstalled,
              items: [for (final r in runtimes) TRSelectItem(value: r, label: r)],
              onValueChange: (v) => setState(() => _runtime = v),
            ),
        ],
      ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: TRSpacing.small,
        children: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context),
            child: Text(context.l10n.commonCancel),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: _submit,
            child: Text(context.l10n.environmentsCreate),
          ),
        ],
      ),
    );
  }
}

class _TypeOption extends StatelessWidget {
  const _TypeOption({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    return Semantics(
      button: true,
      selected: selected,
      label: '$title, $subtitle',
      excludeSemantics: true,
      child: MouseRegion(
        cursor: SystemMouseCursors.click,
        child: GestureDetector(
          onTap: onTap,
          child: AnimatedContainer(
            duration: TRMotion.fast,
            padding: const EdgeInsets.all(TRSpacing.medium),
            decoration: BoxDecoration(
              color: selected ? colors.surfaceSelected : colors.surface,
              border: Border.all(color: selected ? colors.focus : colors.border, width: selected ? 2 : 1),
              borderRadius: const BorderRadius.all(TRRadii.large),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: TRSpacing.extraSmall,
              children: [
                Icon(icon, size: 18, color: colors.text),
                const SizedBox(height: TRSpacing.extraSmall),
                TRText(title, weight: TRTextWeight.medium),
                TRText(subtitle, variant: TRTextVariant.caption, color: TRTextColor.muted),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _PairingDialog extends StatelessWidget {
  const _PairingDialog({required this.env, required this.token, required this.host});

  final String env;
  final String token;
  final String host;

  @override
  Widget build(BuildContext context) {
    final command =
        'ENVD_HUB_URL=ws://$host:7100 ENVD_NAME=$env ENVD_TOKEN=$token \\\n'
        '  envd --mode read-only --root ~/Documents';
    return TRDialog(
      title: Text(context.l10n.environmentsConnectYourComputer),
      description: Text(context.l10n.environmentsRunThisOnTheComputerTheToken),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: TRSpacing.medium,
        children: [
          CodeBlock(text: command, language: 'bash'),
          TRText(
            context.l10n.environmentsModeReadOnlyLetsTheAgentOnly,
            variant: TRTextVariant.bodySm,
            color: TRTextColor.muted,
          ),
        ],
      ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: TRSpacing.small,
        children: [
          TRButton(
            appearance: TRAppearance.outline,
            onPressed: () => Clipboard.setData(ClipboardData(text: command)),
            leading: const Icon(LucideIcons.copy),
            child: Text(context.l10n.commonCopy),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => Navigator.pop(context),
            child: Text(context.l10n.chatDone),
          ),
        ],
      ),
    );
  }
}
