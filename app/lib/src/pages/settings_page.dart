import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../widgets.dart';
import 'llm_fields.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    required this.config,
    required this.onSignOut,
    required this.onUnauthorized,
    this.leading,
    super.key,
  });

  final CoreConfig config;
  final VoidCallback onSignOut;
  final VoidCallback onUnauthorized;
  final Widget? leading;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final CoreApi _api = CoreApi(widget.config);
  LlmFieldsController? _llm;
  LlmSettings? _saved;
  List<SessionInfo>? _sessions;
  String? _error;
  bool _saving = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    _llm?.dispose();
    super.dispose();
  }

  void _snack(String message) =>
      ScaffoldMessenger.maybeOf(context)?.showSnackBar(SnackBar(content: Text(message)));

  Future<void> _guard(Future<void> Function() f) async {
    try {
      await f();
    } on ApiException catch (e) {
      if (e.unauthorized) {
        widget.onUnauthorized();
        return;
      }
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _load() => _guard(() async {
    final llm = await _api.llmSettings();
    final sessions = await _api.sessions();
    if (!mounted) return;
    setState(() {
      _saved = llm;
      _llm?.dispose();
      _llm = LlmFieldsController(
        baseUrl: llm.baseUrl,
        model: llm.model,
        serverHasKey: llm.keySource != 'none',
      );
      _sessions = sessions;
    });
  });

  Future<void> _saveLlm() async {
    final llm = _llm!;
    setState(() {
      _saving = true;
      _error = null;
    });
    await _guard(() async {
      final saved = await _api.saveLlmSettings(
        baseUrl: llm.baseUrl.text.trim(),
        apiKey: llm.apiKeyOrNull,
        model: llm.model.text.trim(),
      );
      llm.apiKey.clear();
      setState(() => _saved = saved);
      _snack('Saved. New messages use ${saved.model}.');
    });
    if (mounted) setState(() => _saving = false);
  }

  Future<void> _revoke(SessionInfo s) => _guard(() async {
    await _api.revokeSession(s.id);
    if (s.current) {
      widget.onSignOut();
      return;
    }
    await _load();
    _snack('Signed out ${s.name}.');
  });

  Future<void> _changePassword() async {
    final changed = await showTRDialog<bool>(
      context: context,
      builder: (_) => _PasswordDialog(api: _api),
    );
    if (changed == true && mounted) _snack('Password changed.');
  }

  @override
  Widget build(BuildContext context) {
    final llm = _llm;
    final sessions = _sessions;
    return PageBody(
      header: TRPaneHeader(leading: widget.leading, title: const Text('Settings')),
      children: [
        if (_error != null) ErrorAlert(_error!),
        Section(
          title: 'Language model',
          description: switch (_saved?.keySource) {
            'custom' => 'Any OpenAI-compatible API. Using the key saved here.',
            'server' => 'Any OpenAI-compatible API. Using the key from the server environment.',
            null => null,
            _ => 'Any OpenAI-compatible API. No API key is configured.',
          },
          footer: [
            TRButton(
              intent: TRIntent.primary,
              loading: _saving,
              onPressed: llm == null || _saving ? null : _saveLlm,
              child: const Text('Save'),
            ),
          ],
          child: llm == null ? const Center(child: TRSpinner()) : LlmFields(controller: llm, api: _api),
        ),
        Section(
          title: 'Devices',
          description: 'Apps and browsers signed in to this server.',
          child: sessions == null
              ? const Center(child: TRSpinner())
              : Column(
                  children: [
                    for (final (i, s) in sessions.indexed) ...[
                      if (i > 0) const TRSeparator(),
                      _DeviceRow(session: s, onRevoke: () => _revoke(s)),
                    ],
                  ],
                ),
        ),
        Section(
          title: 'Account',
          description: 'One password protects this server.',
          child: Wrap(
            spacing: TRSpacing.small,
            runSpacing: TRSpacing.small,
            children: [
              TRButton(
                appearance: TRAppearance.outline,
                onPressed: _changePassword,
                child: const IconLabel(LucideIcons.keyRound, 'Change password'),
              ),
              TRButton(
                appearance: TRAppearance.outline,
                onPressed: widget.onSignOut,
                child: const IconLabel(LucideIcons.logOut, 'Sign out'),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _DeviceRow extends StatelessWidget {
  const _DeviceRow({required this.session, required this.onRevoke});

  final SessionInfo session;
  final VoidCallback onRevoke;

  @override
  Widget build(BuildContext context) {
    final colors = context.tinyrackTheme;
    final s = session;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: TRSpacing.medium),
      child: Row(
        spacing: TRSpacing.medium,
        children: [
          Icon(_icon(s.name), size: 18, color: colors.textMuted),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              spacing: TRSpacing.extraSmall,
              children: [
                Row(
                  spacing: TRSpacing.small,
                  children: [
                    Flexible(child: TRText(s.name, truncate: true)),
                    if (s.current) const TRBadge(variant: TRStatusVariant.info, child: Text('This device')),
                  ],
                ),
                TRText(
                  'Active ${_ago(s.lastSeen)} · signed in ${_ago(s.createdAt)}',
                  variant: TRTextVariant.bodySm,
                  color: TRTextColor.muted,
                ),
              ],
            ),
          ),
          TRButton(
            appearance: TRAppearance.ghost,
            intent: TRIntent.danger,
            onPressed: onRevoke,
            child: Text(s.current ? 'Sign out' : 'Revoke'),
          ),
        ],
      ),
    );
  }

  static IconData _icon(String name) {
    final n = name.toLowerCase();
    if (n.contains('browser') || n.contains('web')) return LucideIcons.globe;
    if (n.contains('android') || n.contains('iphone') || n.contains('phone')) return LucideIcons.smartphone;
    return LucideIcons.monitor;
  }

  static String _ago(DateTime t) {
    final d = DateTime.now().difference(t);
    if (d.inMinutes < 1) return 'just now';
    if (d.inHours < 1) return '${d.inMinutes} min ago';
    if (d.inDays < 1) return '${d.inHours} h ago';
    return '${d.inDays} d ago';
  }
}

class _PasswordDialog extends StatefulWidget {
  const _PasswordDialog({required this.api});

  final CoreApi api;

  @override
  State<_PasswordDialog> createState() => _PasswordDialogState();
}

class _PasswordDialogState extends State<_PasswordDialog> {
  final _current = TextEditingController();
  final _next = TextEditingController();
  String? _error;
  bool _busy = false;

  Future<void> _submit() async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      await widget.api.changePassword(_current.text, _next.text);
      if (mounted) Navigator.pop(context, true);
    } on ApiException catch (e) {
      setState(() => _error = e.message);
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return TRDialog(
      title: const Text('Change password'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRTextField(label: 'Current password', controller: _current, obscureText: true, autofocus: true),
          TRTextField(
            label: 'New password',
            helperText: 'At least 8 characters.',
            controller: _next,
            obscureText: true,
            onSubmitted: (_) => _submit(),
          ),
          if (_error != null) ErrorAlert(_error!),
        ],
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
            intent: TRIntent.primary,
            loading: _busy,
            onPressed: _busy ? null : _submit,
            child: const Text('Change'),
          ),
        ],
      ),
    );
  }
}
