import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

class EnvironmentsPage extends StatefulWidget {
  const EnvironmentsPage({required this.config, super.key});

  final CoreConfig config;

  @override
  State<EnvironmentsPage> createState() => _EnvironmentsPageState();
}

class _EnvironmentsPageState extends State<EnvironmentsPage> {
  late final EnvApi _api = EnvApi(widget.config);
  List<EnvInfo>? _envs;
  String? _error;
  String? _notice;

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final envs = await _api.list();
      setState(() {
        _envs = envs;
        _error = null;
      });
    } catch (e) {
      setState(() => _error = '$e');
    }
  }

  Future<void> _run(Future<String?> Function() action) async {
    try {
      final notice = await action();
      setState(() => _notice = notice);
    } catch (e) {
      setState(() => _error = '$e');
    }
    await _refresh();
  }

  Future<void> _create() async {
    final runtimes = await _api.runtimes().catchError((_) => <String>[]);
    if (!mounted) return;
    final result = await showTRDialog<_NewEnv>(
      context: context,
      builder: (_) => _CreateDialog(runtimes: runtimes),
    );
    if (result == null) return;
    await _run(() async {
      final created = await _api.create(
        name: result.name,
        provider: result.provider,
        runtime: result.runtime,
      );
      final token = created.pairingToken;
      if (token != null && mounted) {
        await showTRDialog<void>(
          context: context,
          builder: (_) => _PairingDialog(env: result.name, token: token),
        );
      }
      return 'Created ${result.name}';
    });
  }

  @override
  Widget build(BuildContext context) {
    final envs = _envs;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TRPaneHeader(
          title: const Text('Environments'),
          description: const Text(
            'Sandboxes and computers the agent can work in.',
          ),
          actions: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: _refresh,
              child: const Text('Refresh'),
            ),
            TRButton(
              intent: TRIntent.primary,
              onPressed: _create,
              child: const Text('Add'),
            ),
          ],
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              if (_error != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: TRAlert(
                    variant: TRStatusVariant.danger,
                    title: const Text('Error'),
                    description: Text(_error!),
                  ),
                ),
              if (_notice != null)
                Padding(
                  padding: const EdgeInsets.only(bottom: 12),
                  child: TRAlert(
                    variant: TRStatusVariant.success,
                    title: Text(_notice!),
                  ),
                ),
              if (envs == null)
                const Center(child: TRSpinner())
              else if (envs.isEmpty)
                const Center(
                  child: TRText(
                    'No environments yet.',
                    color: TRTextColor.muted,
                  ),
                )
              else
                for (final env in envs)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: _EnvCard(
                      env: env,
                      onRepair: (level) =>
                          _run(() => _api.repair(env.name, level)),
                      onDelete: () => _run(() async {
                        await _api.delete(env.name);
                        return 'Deleted ${env.name}';
                      }),
                    ),
                  ),
            ],
          ),
        ),
      ],
    );
  }
}

class _EnvCard extends StatelessWidget {
  const _EnvCard({
    required this.env,
    required this.onRepair,
    required this.onDelete,
  });

  final EnvInfo env;
  final ValueChanged<String> onRepair;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final isNode = env.provider == 'node';
    final stateVariant = switch (env.state) {
      'connected' => TRStatusVariant.success,
      'repairing' || 'starting' => TRStatusVariant.warning,
      _ => TRStatusVariant.danger,
    };
    return TRCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TRCardHeader(
            children: [
              TRCardTitle(
                child: Row(
                  spacing: 8,
                  children: [
                    Icon(
                      isNode ? Icons.computer : Icons.inventory_2_outlined,
                      size: 18,
                    ),
                    Text(env.name),
                    TRBadge(variant: stateVariant, child: Text(env.state)),
                    TRBadge(
                      child: Text(
                        env.mode == 'read_only' ? 'read-only' : 'read-write',
                      ),
                    ),
                  ],
                ),
              ),
              TRCardDescription(
                child: Text(
                  [
                    isNode
                        ? 'My computer'
                        : 'Sandbox (${env.runtime ?? 'docker'})',
                    if (env.hostname != null) env.hostname!,
                    if (env.roots.isNotEmpty) 'roots: ${env.roots.join(', ')}',
                    if (env.snapshots.isNotEmpty)
                      'snapshots: ${env.snapshots.join(', ')}',
                  ].join(' · '),
                ),
              ),
            ],
          ),
          TRCardFooter(
            children: [
              if (!isNode) ...[
                TRButton(
                  appearance: TRAppearance.outline,
                  onPressed: () => onRepair('restart'),
                  child: const Text('Restart'),
                ),
                TRButton(
                  appearance: TRAppearance.outline,
                  onPressed: () => onRepair('rebuild'),
                  child: const Text('Rebuild'),
                ),
              ],
              TRButton(
                appearance: TRAppearance.ghost,
                intent: TRIntent.danger,
                onPressed: onDelete,
                child: const Text('Delete'),
              ),
            ],
          ),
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
  const _CreateDialog({required this.runtimes});

  final List<String> runtimes;

  @override
  State<_CreateDialog> createState() => _CreateDialogState();
}

class _CreateDialogState extends State<_CreateDialog> {
  final _name = TextEditingController();
  String _provider = 'docker';
  String? _runtime;

  @override
  Widget build(BuildContext context) {
    final runtimes = widget.runtimes.where((r) => !r.contains('.')).toList();
    return TRDialog(
      title: const Text('Add environment'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: 12,
        children: [
          TRTextField(
            label: 'Name',
            controller: _name,
            placeholder: 'sandbox-1',
          ),
          TRSelect<String>(
            label: 'Type',
            defaultValue: _provider,
            items: const [
              TRSelectItem(value: 'docker', label: 'Sandbox (container)'),
              TRSelectItem(value: 'node', label: 'My computer'),
            ],
            onValueChange: (v) => setState(() => _provider = v ?? 'docker'),
          ),
          if (_provider == 'docker' && runtimes.isNotEmpty)
            TRSelect<String>(
              label: 'Runtime',
              placeholder: 'Default',
              items: [
                for (final r in runtimes) TRSelectItem(value: r, label: r),
              ],
              onValueChange: (v) => setState(() => _runtime = v),
            ),
        ],
      ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: 8,
        children: [
          TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Navigator.pop(context),
            child: const Text('Cancel'),
          ),
          TRButton(
            intent: TRIntent.primary,
            onPressed: () => Navigator.pop(
              context,
              _NewEnv(
                _name.text.trim(),
                _provider,
                _provider == 'docker' ? _runtime : null,
              ),
            ),
            child: const Text('Create'),
          ),
        ],
      ),
    );
  }
}

class _PairingDialog extends StatelessWidget {
  const _PairingDialog({required this.env, required this.token});

  final String env;
  final String token;

  @override
  Widget build(BuildContext context) {
    final command =
        'ENVD_HUB_URL=ws://<hub-host>:7100 ENVD_NAME=$env ENVD_TOKEN=$token \\\n'
        '  envd --mode read-only --root ~/Documents';
    return TRDialog(
      title: const Text('Connect your computer'),
      description: const Text(
        'Run envd on the computer. Choose --mode read-only or read-write, and '
        'list every directory the agent may access with --root. The token is shown only once.',
      ),
      content: TRCodeBlock(code: command),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: 8,
        children: [
          TRButton(
            appearance: TRAppearance.outline,
            onPressed: () => Clipboard.setData(ClipboardData(text: command)),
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
