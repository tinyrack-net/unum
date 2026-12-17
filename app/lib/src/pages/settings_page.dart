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
    super.key,
  });

  final CoreConfig config;
  final VoidCallback onSignOut;
  final VoidCallback onUnauthorized;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final CoreApi _api = CoreApi(widget.config);
  LlmFieldsController? _llm;
  LlmSettings? _saved;
  List<SessionInfo>? _sessions;
  String? _error;
  String? _notice;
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
      _notice = null;
    });
    await _guard(() async {
      final saved = await _api.saveLlmSettings(
        baseUrl: llm.baseUrl.text.trim(),
        apiKey: llm.apiKeyOrNull,
        model: llm.model.text.trim(),
      );
      llm.apiKey.clear();
      setState(() {
        _saved = saved;
        _notice = 'Saved. New messages use ${saved.model}.';
      });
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
  });

  Future<void> _changePassword() async {
    final changed = await showTRDialog<bool>(
      context: context,
      builder: (_) => _PasswordDialog(api: _api),
    );
    if (changed == true && mounted) setState(() => _notice = 'Password changed.');
  }

  @override
  Widget build(BuildContext context) {
    final llm = _llm;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TRPaneHeader(
          title: const Text('Settings'),
          description: Text(CoreConfig.normalize(widget.config.baseUrl)),
          actions: [
            TRButton(
              appearance: TRAppearance.outline,
              onPressed: widget.onSignOut,
              child: const Text('Sign out'),
            ),
          ],
        ),
        Expanded(
          child: ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 720),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    spacing: 16,
                    children: [
                      if (_error != null) ErrorAlert(_error!),
                      if (_notice != null) TRAlert(variant: TRStatusVariant.success, title: Text(_notice!)),
                      TRCard(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TRCardHeader(
                              children: [
                                const TRCardTitle(child: Text('Language model')),
                                TRCardDescription(
                                  child: Text(switch (_saved?.keySource) {
                                    'custom' => 'Using the API key saved in settings.',
                                    'server' => 'Using the API key from the server environment.',
                                    _ => 'No API key configured.',
                                  }),
                                ),
                              ],
                            ),
                            TRCardContent(
                              child: llm == null
                                  ? const Center(child: TRSpinner())
                                  : LlmFields(controller: llm, api: _api),
                            ),
                            TRCardFooter(
                              children: [
                                TRButton(
                                  intent: TRIntent.primary,
                                  loading: _saving,
                                  onPressed: llm == null || _saving ? null : _saveLlm,
                                  child: const Text('Save'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                      TRCard(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            const TRCardHeader(
                              children: [
                                TRCardTitle(child: Text('Devices')),
                                TRCardDescription(child: Text('Apps and browsers signed in to this server.')),
                              ],
                            ),
                            TRCardContent(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  for (final s in _sessions ?? const <SessionInfo>[])
                                    ListTile(
                                      contentPadding: EdgeInsets.zero,
                                      leading: const Icon(Icons.devices_other),
                                      title: Row(
                                        spacing: 8,
                                        children: [
                                          Flexible(child: Text(s.name)),
                                          if (s.current)
                                            const TRBadge(
                                              variant: TRStatusVariant.info,
                                              child: Text('This device'),
                                            ),
                                        ],
                                      ),
                                      subtitle: Text('Last active ${_ago(s.lastSeen)}'),
                                      trailing: TRButton(
                                        appearance: TRAppearance.ghost,
                                        intent: TRIntent.danger,
                                        onPressed: () => _revoke(s),
                                        child: Text(s.current ? 'Sign out' : 'Revoke'),
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            TRCardFooter(
                              children: [
                                TRButton(
                                  appearance: TRAppearance.outline,
                                  onPressed: _changePassword,
                                  child: const Text('Change password'),
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  String _ago(DateTime t) {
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
        spacing: 12,
        children: [
          TRTextField(label: 'Current password', controller: _current, obscureText: true),
          TRTextField(label: 'New password', controller: _next, obscureText: true),
          if (_error != null) ErrorAlert(_error!),
        ],
      ),
      actions: Row(
        mainAxisAlignment: MainAxisAlignment.end,
        spacing: 8,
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
