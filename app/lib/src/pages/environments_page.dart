import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';
import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../core_client.dart';
import '../editor.dart';
import '../widgets.dart';
import '../session.dart';
import '../demo/demo_session.dart';
import '../loading.dart';

class EnvironmentsPage extends StatefulWidget {
  const EnvironmentsPage({required this.session, required this.onUnauthorized, this.leading, super.key});

  final AppSession session;
  final VoidCallback onUnauthorized;
  final Widget? leading;

  @override
  State<EnvironmentsPage> createState() => _EnvironmentsPageState();
}

class _EnvironmentsPageState extends State<EnvironmentsPage> {
  late final CoreApi _api = widget.session.api;
  List<EnvInfo>? _envs;
  String? _error;
  String? _busy;

  @override
  void initState() {
    super.initState();
    _envs = widget.session.queries.peek(Queries.envs);

    _refresh();
  }

  void _toast(String message, {bool error = false}) {
    if (!mounted) return;
    setState(() => _error = error ? message : null);
    if (!error) {
      snack(context, message);
    }
  }

  Future<void> _refresh() async {
    if (_envs == null && _error != null && mounted) setState(() => _error = null);
    try {
      final envs = await widget.session.fetchEnvironments();
      if (!mounted) return;
      setState(() => _envs = envs);
      widget.session.onScenario(context, 'env.create', _create);
      if (envs.isNotEmpty) {
        widget.session.onScenario(context, 'env.edit', () => _edit(envs.first));
        widget.session.onScenario(context, 'env.delete', () => _delete(envs.first));
      }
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
    final result = await showTREditor<String>(
      context: context,
      builder: (_) => _CreateDialog(existing: {...?_envs?.map((e) => e.name)}),
    );
    if (result == null) return;
    await _run(result, () async {
      final created = await _api.createEnv(name: result, provider: 'node');
      final token = created.pairingToken;
      if (token != null && mounted) {
        final host = CoreConfig.normalize(widget.session.config!.baseUrl).replaceFirst('http', 'ws');
        await showTRViewer<void>(
          context: context,
          barrierDismissible: false,
          builder: (_) => _PairingDialog(inline: true, env: result, token: token, host: host),
          wideBuilder: (_) => _PairingDialog(env: result, token: token, host: host),
        );
      }
      return 'Registered $result';
    });
  }

  Future<void> _edit(EnvInfo env) async {
    final details = await showTREditor<(String, String)>(
      context: context,
      builder: (_) => _EditEnvironment(env),
    );
    if (details == null || !mounted) return;
    final message = context.l10n.environmentSaved;
    await _run(env.name, () async {
      await _api.setEnvDetails(env.name, details.$1, details.$2);
      return message;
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
    final ok = await showTRAlertDialog<bool>(
      context: context,
      builder: (context) => TRAlertDialog(
        title: Text('Disconnect ${env.name}?'),
        description: const Text('This revokes the pairing. The environment and its files are not deleted.'),
        actions: [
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
        paneActions: [
          TRPaneAction(
            iconOnly: true,
            label: context.l10n.environmentsRefresh,
            icon: LucideIcons.refreshCw,
            onPressed: _refresh,
          ),
          TRPaneAction(
            intent: TRIntent.primary,
            onPressed: _create,
            icon: LucideIcons.plus,
            label: context.l10n.environmentsAdd,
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
              onEdit: () => _edit(env),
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
          Icon(LucideIcons.server, size: TRSpacing.extraLarge, color: colors.textMuted),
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
      SizedBox.square(
        dimension: TRControlMetrics.largeHeight,
        child: TRSkeleton(shape: TRSkeletonShape.rectangle),
      ),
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
  const _EnvCard({
    required this.env,
    required this.busy,
    required this.onToggle,
    required this.onEdit,
    required this.onDelete,
  });

  final EnvInfo env;
  final bool busy;
  final ValueChanged<bool>? onToggle;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final isNode = env.provider == 'node';
    final (stateColor, stateLabel) = switch (env.state) {
      'connected' => (colors.successForeground, context.l10n.environmentsConnected),
      _ => (colors.textMuted, context.l10n.environmentsDisconnected),
    };
    final meta = <String>[
      if (!env.enabled) context.l10n.agentsDisabled,
      if (env.displayName != env.name) env.name,
      if (env.wsl case final wsl?)
        'WSL ${wsl.version} · ${wsl.parentEnv}'
      else
        isNode ? 'Computer' : 'Sandbox',
      if (env.hostname != null && isNode) env.hostname!,
    ];
    final phone = TRUiDensityScope.of(context) == TRUiDensity.comfortable;
    final status = _StatusDot(color: stateColor, label: stateLabel);
    final actions = <Widget>[
      Semantics(
        container: true,
        child: TRSwitch(
          semanticLabel: env.displayName,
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
          label: context.l10n.environmentActions(env.displayName),
          menuChildren: [
            TRMenuItem(
              leadingIcon: const Icon(LucideIcons.pencil),
              onPressed: onEdit,
              child: Text(context.l10n.commonEdit),
            ),
            TRMenuItem(
              leadingIcon: const Icon(LucideIcons.unlink),
              onPressed: onDelete,
              child: const Text('Disconnect'),
            ),
          ],
        ),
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
                width: TRControlMetrics.largeHeight,
                height: TRControlMetrics.largeHeight,
                decoration: BoxDecoration(
                  color: colors.surfaceMuted,
                  borderRadius: const BorderRadius.all(TRRadii.large),
                ),
                child: Icon(
                  isNode ? LucideIcons.laptop : LucideIcons.box,
                  size: TRControlMetrics.largeIcon,
                  color: colors.text,
                ),
              ),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  spacing: TRSpacing.extraSmall,
                  children: [
                    Row(
                      spacing: TRSpacing.small,
                      children: [
                        Flexible(
                          child: TRText(env.displayName, variant: TRTextVariant.headingSm, truncate: !phone),
                        ),
                        if (!phone) status,
                      ],
                    ),
                    TRText(meta.join('  ·  '), variant: TRTextVariant.bodySm, color: TRTextColor.muted),
                  ],
                ),
              ),
              if (!phone) ...actions,
            ],
          ),
          if (env.description.isNotEmpty) TRText(env.description, variant: TRTextVariant.bodySm),
          if (phone)
            Row(
              spacing: TRSpacing.medium,
              children: [
                Expanded(child: status),
                ...actions,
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
        width: TRSpacing.small,
        height: TRSpacing.small,
        decoration: BoxDecoration(color: color, shape: BoxShape.circle),
      ),
      Flexible(
        child: TRText(label, variant: TRTextVariant.caption, color: TRTextColor.muted),
      ),
    ],
  );
}

class _EditEnvironment extends StatefulWidget {
  const _EditEnvironment(this.env);
  final EnvInfo env;

  @override
  State<_EditEnvironment> createState() => _EditEnvironmentState();
}

class _EditEnvironmentState extends State<_EditEnvironment> {
  late String name = widget.env.displayName;
  late String description = widget.env.description;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final nameLength = name.trim().runes.length;
    final length = description.trim().runes.length;
    final valid = nameLength > 0 && nameLength <= 80 && length <= 1000;
    return AppEditor(
      title: Text(l.environmentEdit),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.medium,
        children: [
          TRText(l.environmentPurposeHint, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
          TRTextField(
            label: '${l.environmentDisplayName} ($nameLength/80)',
            initialValue: widget.env.displayName,
            autofocus: true,
            onChanged: (v) => setState(() => name = v),
          ),
          TRText('${l.environmentDescription} ($length/1000)', variant: TRTextVariant.label),
          TRTextarea(
            name: l.environmentDescription,
            initialValue: widget.env.description,
            minLines: 3,
            onChanged: (v) => setState(() => description = v),
          ),
        ],
      ),

      changed: name != widget.env.displayName || description != widget.env.description,
      primaryAction: TRButton(
        intent: TRIntent.primary,
        onPressed: valid ? () => Navigator.pop(context, (name.trim(), description.trim())) : null,
        child: Text(l.commonSave),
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
    return AppEditor(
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
            onEditingComplete: _name.clearComposing,
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      fields: {_name: ''},
      primaryAction: TRButton(
        intent: TRIntent.primary,
        onPressed: _submit,
        child: Text(context.l10n.environmentsAdd),
      ),
    );
  }
}

class _PairingDialog extends StatelessWidget {
  final bool inline;
  const _PairingDialog({this.inline = false, required this.env, required this.token, required this.host});

  final String env;
  final String token;
  final String host;

  @override
  Widget build(BuildContext context) {
    final command = 'ENVD_HUB_URL=$host ENVD_NAME=$env ENVD_TOKEN=$token envd';
    final title = Text(context.l10n.environmentsConnectYourComputer);
    final done = TRButton(
      intent: TRIntent.primary,
      onPressed: () => Navigator.pop(context),
      child: Text(context.l10n.chatDone),
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      spacing: TRSpacing.medium,
      children: [
        TRText(context.l10n.environmentsRunThisOnTheComputerTheToken),
        CodeBlock(text: command, language: 'bash'),
        TRText(context.l10n.environmentsFullShell, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
      ],
    );
    if (inline) return TREditor(title: title, content: content, primaryAction: done);
    return TRDialog(
      title: title,
      content: content,
      actions: Wrap(
        spacing: TRSpacing.small,
        children: [
          TRButton(
            appearance: TRAppearance.outline,
            onPressed: () => Clipboard.setData(ClipboardData(text: command)),
            leading: const Icon(LucideIcons.copy),
            child: Text(context.l10n.commonCopy),
          ),
          done,
        ],
      ),
    );
  }
}
