import 'package:agent_app/src/l10n/localization.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../core_client.dart';
import '../widgets.dart';
import '../loading.dart';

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
    if (_envs == null && _error != null && mounted) setState(() => _error = null);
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
    final result = await showTRDialog<String>(
      context: context,
      builder: (_) => _CreateDialog(existing: {...?_envs?.map((e) => e.name)}),
    );
    if (result == null) return;
    await _run(result, () async {
      final created = await _api.createEnv(name: result, provider: 'node');
      final token = created.pairingToken;
      if (token != null && mounted) {
        await showTRDialog<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _PairingDialog(
            env: result,
            token: token,
            host: CoreConfig.normalize(widget.config.baseUrl).replaceFirst('http', 'ws'),
          ),
        );
      }
      return 'Registered $result';
    });
  }

  Future<void> _toggle(EnvInfo env, bool enabled) async {
    if (_busy != null) return;
    setState(() {
      _busy = env.name;
      _error = null;
    });
    try {
      final saved = await _api.setEnvEnabled(env.name, enabled);
      if (mounted) {
        setState(
          () => _envs = [
            for (final item in _envs!)
              if (item.name == saved.name) saved else item,
          ],
        );
      }
    } on ApiException catch (e) {
      if (e.unauthorized) return widget.onUnauthorized();
      if (mounted) _toast(e.message, error: true);
    } finally {
      if (mounted) setState(() => _busy = null);
    }
  }

  Future<void> _delete(EnvInfo env) async {
    final ok = await showTRDialog<bool>(
      context: context,
      builder: (context) => TRDialog(
        title: Text('Disconnect ${env.name}?'),
        description: const Text('This revokes the pairing. The environment and its files are not deleted.'),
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
              child: const Text('Disconnect'),
            ),
          ],
        ),
      ),
    );
    if (ok != true) return;
    await _run(env.name, () async {
      await _api.deleteEnv(env.name);
      return 'Disconnected ${env.name}';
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
        TRText(context.l10n.environmentToggleHint, color: TRTextColor.muted),
        if (_error != null) ErrorAlert(_error!),
        if (envs == null && _error == null)
          const LoadingRegion(
            child: Column(spacing: TRSpacing.large, children: [_loadingEnvironment, _loadingEnvironment]),
          )
        else if (envs == null)
          TRButton(onPressed: _refresh, child: Text(context.l10n.routerRetry))
        else if (envs.isEmpty)
          _Empty(onAdd: _create)
        else
          for (final env in envs)
            _EnvCard(
              env: env,
              busy: _busy == env.name,
              onToggle: _busy == null ? (v) => _toggle(env, v) : null,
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
            'Connect an environment to run code.',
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

const _loadingEnvironment = TRCard(
  padding: TRCardPadding.lg,
  child: Row(
    spacing: TRSpacing.medium,
    children: [
      SizedBox.square(dimension: 40, child: TRSkeleton(shape: TRSkeletonShape.rectangle)),
      Expanded(
        child: Column(
          spacing: TRSpacing.extraSmall,
          children: [
            Row(
              spacing: TRSpacing.small,
              children: [
                Flexible(child: LoadingLine(.8)),
                Flexible(child: LoadingLine(.45)),
              ],
            ),
            LoadingLine(.65),
          ],
        ),
      ),
      loadingSwitch,
      loadingMenu,
    ],
  ),
);

class _EnvCard extends StatelessWidget {
  const _EnvCard({required this.env, required this.busy, required this.onToggle, required this.onDelete});

  final EnvInfo env;
  final bool busy;
  final ValueChanged<bool>? onToggle;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final isNode = env.provider == 'node';
    final (stateColor, stateLabel) = switch (env.state) {
      'connected' => (colors.successForeground, context.l10n.environmentsOnline),
      'starting' => (colors.warningForeground, context.l10n.environmentsStarting),
      _ => (colors.dangerForeground, context.l10n.environmentsOffline),
    };
    final meta = <String>[
      if (!env.enabled) context.l10n.agentsDisabled,
      isNode ? 'Computer' : 'Sandbox',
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
              Semantics(
                container: true,
                child: TRSwitch(
                  semanticLabel: env.name,
                  checked: env.enabled,
                  disabled: onToggle == null,
                  onCheckedChange: onToggle,
                ),
              ),
              if (busy)
                const TRSpinner()
              else
                TRMenu.icon(
                  icon: const Icon(LucideIcons.ellipsis),
                  label: context.l10n.environmentActions(env.name.toString()),
                  menuChildren: [
                    TRMenuItem(
                      leadingIcon: const Icon(LucideIcons.unlink),
                      onPressed: onDelete,
                      child: const Text('Disconnect'),
                    ),
                  ],
                ),
            ],
          ),
          if (env.roots.isNotEmpty)
            Wrap(
              spacing: TRSpacing.small,
              runSpacing: TRSpacing.small,
              children: [for (final r in env.roots) _Chip(icon: LucideIcons.folder, label: r)],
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

class _CreateDialog extends StatefulWidget {
  const _CreateDialog({required this.existing});
  final Set<String> existing;

  @override
  State<_CreateDialog> createState() => _CreateDialogState();
}

class _CreateDialogState extends State<_CreateDialog> {
  final _name = TextEditingController();
  String? _nameError;

  static final _valid = RegExp(r'^[a-z0-9][a-z0-9-]{0,39}$');

  @override
  void dispose() {
    _name.dispose();
    super.dispose();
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
    Navigator.pop(context, name);
  }

  @override
  Widget build(BuildContext context) {
    return TRDialog(
      title: Text(context.l10n.environmentsAddEnvironment),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRTextField(
            label: context.l10n.commonName,
            controller: _name,
            errorText: _nameError,
            autofocus: true,
            onChanged: (_) => setState(() => _nameError = null),
            onSubmitted: (_) => _submit(),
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
          TRButton(intent: TRIntent.primary, onPressed: _submit, child: const Text('Register')),
        ],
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
        'ENVD_HUB_URL=$host ENVD_NAME=$env ENVD_TOKEN=$token '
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
