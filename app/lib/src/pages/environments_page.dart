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
      return 'Created ${result.name}';
    });
  }

  Future<void> _delete(EnvInfo env) async {
    final ok = await showTRDialog<bool>(
      context: context,
      builder: (context) => TRDialog(
        title: Text('Delete ${env.name}?'),
        description: Text(
          env.provider == 'node'
              ? 'The computer will be disconnected. Files on it are not touched.'
              : 'The sandbox, its /workspace files and all snapshots are deleted. This cannot be undone.',
        ),
        actions: Row(
          mainAxisAlignment: MainAxisAlignment.end,
          spacing: TRSpacing.small,
          children: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: const Text('Cancel'),
            ),
            TRButton(
              intent: TRIntent.danger,
              onPressed: () => Navigator.pop(context, true),
              child: const Text('Delete'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    await _run(env.name, () async {
      await _api.deleteEnv(env.name);
      return 'Deleted ${env.name}';
    });
  }

  @override
  Widget build(BuildContext context) {
    final envs = _envs;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Environments'),
        contentMaxWidth: pageMaxWidth,
        actions: [
          TRIconButton(
            appearance: TRAppearance.ghost,
            label: 'Refresh',
            icon: const Icon(LucideIcons.refreshCw),
            onPressed: _refresh,
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: _create,
            leading: const Icon(LucideIcons.plus),
            child: const Text('Add'),
          ),
        ],
      ),
      children: [
        const TRText(
          'Places where the agent runs code. Sandboxes are isolated containers that can be '
          'snapshotted and rebuilt; computers are your own machines running envd.',
          color: TRTextColor.muted,
        ),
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
          const TRText('No environments yet', variant: TRTextVariant.headingSm),
          const TRText(
            'Add a sandbox so the agent has somewhere to run code.',
            color: TRTextColor.muted,
            align: TRTextAlign.center,
          ),
          TRButton(
            onPressed: onAdd,
            leading: const Icon(LucideIcons.plus),
            child: const Text('Add environment'),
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
      'connected' => (colors.successForeground, 'Online'),
      'starting' => (colors.warningForeground, 'Starting'),
      'repairing' => (colors.warningForeground, 'Repairing'),
      _ => (colors.dangerForeground, 'Offline'),
    };
    final meta = <String>[
      isNode ? 'Computer' : 'Sandbox · ${env.runtime ?? 'docker'}',
      if (env.hostname != null && isNode) env.hostname!,
      if (env.mode == 'read_only') 'Read-only' else if (isNode) 'Read & write',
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
                  label: 'Actions for ${env.name}',
                  menuChildren: [
                    if (!isNode) ...[
                      TRMenuItem(
                        leadingIcon: const Icon(LucideIcons.rotateCcw),
                        onPressed: () => onRepair('restart', 'Restart'),
                        child: const Text('Restart'),
                      ),
                      if (env.snapshots.isNotEmpty)
                        TRMenuItem(
                          leadingIcon: const Icon(LucideIcons.history),
                          onPressed: () => onRepair('rollback', 'Roll back'),
                          child: Text('Roll back to ${env.snapshots.last}'),
                        ),
                      TRMenuItem(
                        leadingIcon: const Icon(LucideIcons.hammer),
                        onPressed: () => onRepair('rebuild', 'Rebuild'),
                        child: const Text('Rebuild (keeps /workspace)'),
                      ),
                      const TRMenuSeparator(),
                    ],
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.trash2),
                      onPressed: onDelete,
                      child: const Text('Delete'),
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
        ? 'Use lowercase letters, digits and "-" (max 40)'
        : widget.existing.contains(name)
        ? 'An environment with this name already exists'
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
      title: const Text('Add environment'),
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
                  title: 'Sandbox',
                  subtitle: 'Isolated container',
                  selected: _provider == 'docker',
                  onTap: () => setState(() => _provider = 'docker'),
                ),
              ),
              Expanded(
                child: _TypeOption(
                  icon: LucideIcons.laptop,
                  title: 'Computer',
                  subtitle: 'Your own machine',
                  selected: _provider == 'node',
                  onTap: () => setState(() => _provider = 'node'),
                ),
              ),
            ],
          ),
          TRTextField(
            label: 'Name',
            controller: _name,
            errorText: _nameError,
            autofocus: true,
            onChanged: (_) => setState(() => _nameError = null),
            onSubmitted: (_) => _submit(),
          ),
          if (_provider == 'docker' && runtimes.length > 1)
            TRSelect<String>(
              label: 'Runtime',
              placeholder: 'Server default',
              helperText: 'runsc (gVisor) gives stronger isolation when installed.',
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
            child: const Text('Cancel'),
          ),
          TRButton(intent: TRIntent.primary, onPressed: _submit, child: const Text('Create')),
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
      title: const Text('Connect your computer'),
      description: const Text('Run this on the computer. The token is shown only once.'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        mainAxisSize: MainAxisSize.min,
        spacing: TRSpacing.medium,
        children: [
          CodeBlock(text: command, language: 'bash'),
          const TRText(
            '--mode read-only lets the agent only read files. Use --mode read-write to also let it '
            'write files and run commands. Add one --root for every folder it may access.',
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
            child: const Text('Copy'),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => Navigator.pop(context),
            child: const Text('Done'),
          ),
        ],
      ),
    );
  }
}
