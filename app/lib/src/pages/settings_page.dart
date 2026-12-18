import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../router.dart';
import '../session.dart';
import '../widgets.dart';
import 'environments_page.dart';
import 'home_shell.dart';
import 'llm_fields.dart';
import 'mcp_page.dart';
import 'policy_page.dart';
import 'apps_page.dart';
import 'files_page.dart';
import 'skills_page.dart';
import 'this_device_page.dart';
import 'vault_page.dart';

enum SettingsCategory {
  model(LucideIcons.sparkles, 'Language model', 'Provider, API key and model'),
  environments(LucideIcons.server, 'Environments', 'Sandboxes and connected computers'),
  apps(LucideIcons.blocks, 'Mini-apps', 'Review tools, permissions and stored data'),
  files(LucideIcons.folder, 'Files', 'Files shared with the assistant'),
  skills(LucideIcons.bookOpenText, 'Skills', 'Procedures the assistant follows'),
  mcp(LucideIcons.plug, 'MCP', 'Services the assistant can use'),
  vault(LucideIcons.lockKeyhole, 'Vault', 'Sign-ins and tokens the assistant uses'),
  policy(LucideIcons.shieldCheck, 'Policy', 'What the assistant may do on its own'),
  thisDevice(LucideIcons.smartphone, 'This device', 'What the assistant may use here'),
  devices(LucideIcons.monitorSmartphone, 'Signed-in devices', 'Apps and browsers signed in'),
  account(LucideIcons.userRound, 'Account', 'Password and sign out');

  const SettingsCategory(this.icon, this.label, this.description);

  final IconData icon;
  final String label;
  final String description;

  /// Path segment: `this-device` for [thisDevice].
  String get slug => name.replaceAllMapped(RegExp('[A-Z]'), (m) => '-${m[0]!.toLowerCase()}');

  static SettingsCategory? parse(String? slug) => values.where((c) => c.slug == slug).firstOrNull;
}

/// Settings with its own category navigation, around the router's nested
/// navigator ([child]).
///
/// * Phones: `/settings` is the category list; a category is pushed over it,
///   so Back (browser, system or the header button) returns to the list.
/// * Wider windows: the list stays beside the content. `/settings` shows the
///   first category, `/settings/<category>` the chosen one.
///
/// The router owns every page, so history, deep links and Android Back need
/// no code here.
class SettingsShell extends StatelessWidget {
  const SettingsShell({required this.session, required this.location, required this.child, super.key});

  final AppSession session;
  final String location;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final selected = SettingsCategory.parse(Uri.parse(location).pathSegments.elementAtOrNull(1));
    return TRAdaptiveNavigationLayout(
      navigationPaneWidth: TRMeasurements.measureLg,
      navigationPane: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const TRPaneHeader(leading: HomeShell.menuButton, title: Text('Settings')),
          Expanded(child: SettingsCategoryList(selected: selected ?? SettingsCategory.values.first)),
        ],
      ),
      contentPane: child,
    );
  }
}

class SettingsCategoryList extends StatelessWidget {
  const SettingsCategoryList({this.selected, this.compact = false, super.key});

  final SettingsCategory? selected;

  /// Phone list: rows carry a description and push the category.
  final bool compact;

  @override
  Widget build(BuildContext context) => TRNavigationPane(
    children: [
      for (final c in SettingsCategory.values)
        TRNavigationRow(
          leading: Icon(c.icon),
          label: Text(c.label),
          description: compact ? Text(c.description) : null,
          // A chevron promises a deeper page: true on phones, where the
          // category is pushed; beside the content it switches in place.
          disclosure: compact,
          selected: c == selected,
          // `go`, not `push`: /settings/<category> is a child route, so the
          // router stacks it over the list (with the push transition) and the
          // address bar and browser history follow.
          onPressed: () => context.go(Routes.settingsCategory(c)),
        ),
    ],
  );
}

/// `/settings`: the category list on phones, the first category elsewhere.
class SettingsIndexPage extends StatelessWidget {
  const SettingsIndexPage({required this.session, super.key});

  final AppSession session;

  @override
  Widget build(BuildContext context) {
    final compact = TRAdaptiveLayoutScope.of(context).widthClass == TRAdaptiveWidthClass.compact;
    if (!compact) return SettingsCategoryPage(session: session, category: SettingsCategory.values.first);
    return const Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        TRPaneHeader(leading: HomeShell.menuButton, title: Text('Settings')),
        Expanded(child: SettingsCategoryList(compact: true)),
      ],
    );
  }
}

/// `/settings/skills/<id>`: the skill editor, with Back to the list.
class SkillEditorPage extends StatelessWidget {
  const SkillEditorPage({required this.session, required this.id, super.key});

  final AppSession session;
  final String id;

  @override
  Widget build(BuildContext context) => SkillEditor(
    session: session,
    id: id,
    leading: TRIconButton(
      appearance: TRAppearance.ghost,
      label: 'Back to skills',
      icon: const Icon(LucideIcons.arrowLeft),
      onPressed: () => context.go(Routes.skills),
    ),
  );
}

/// `/settings/<category>`.
class SettingsCategoryPage extends StatelessWidget {
  const SettingsCategoryPage({required this.session, required this.category, super.key});

  final AppSession session;
  final SettingsCategory category;

  @override
  Widget build(BuildContext context) {
    final compact = TRAdaptiveLayoutScope.of(context).widthClass == TRAdaptiveWidthClass.compact;
    final leading = compact
        ? TRIconButton(
            appearance: TRAppearance.ghost,
            label: 'Back to settings',
            icon: const Icon(LucideIcons.arrowLeft),
            // Back to the parent route, whether the category was opened from
            // the list or by a deep link.
            onPressed: () => context.go(Routes.settings),
          )
        : null;
    return switch (category) {
      SettingsCategory.model => ModelSettings(session: session, leading: leading),
      SettingsCategory.environments => EnvironmentsPage(
        config: session.config!,
        onUnauthorized: session.unauthorized,
        leading: leading,
      ),
      SettingsCategory.apps => AppsSettings(session: session, leading: leading),
      SettingsCategory.files => FilesSettings(session: session, leading: leading),
      SettingsCategory.skills => SkillsSettings(session: session, leading: leading),
      SettingsCategory.mcp => McpSettings(session: session, leading: leading),
      SettingsCategory.vault => VaultSettings(session: session, leading: leading),
      SettingsCategory.policy => PolicySettings(session: session, leading: leading),
      SettingsCategory.thisDevice => ThisDeviceSettings(session: session, leading: leading),
      SettingsCategory.devices => DeviceSettings(session: session, leading: leading),
      SettingsCategory.account => AccountSettings(session: session, leading: leading),
    };
  }
}

/// Language model provider, key and model.
class ModelSettings extends StatefulWidget {
  const ModelSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<ModelSettings> createState() => _ModelSettingsState();
}

class _ModelSettingsState extends State<ModelSettings> {
  late final CoreApi _api = widget.session.api;
  LlmFieldsController? _llm;
  LlmSettings? _saved;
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

  Future<void> _load() => _guard(widget.session, (e) => setState(() => _error = e), () async {
    final llm = await _api.llmSettings();
    if (!mounted) return;
    setState(() {
      _saved = llm;
      _llm?.dispose();
      _llm = LlmFieldsController(
        baseUrl: llm.baseUrl,
        model: llm.model,
        serverHasKey: llm.keySource != 'none',
      );
    });
  });

  Future<void> _save() async {
    final llm = _llm!;
    setState(() {
      _saving = true;
      _error = null;
    });
    await _guard(widget.session, (e) => setState(() => _error = e), () async {
      final saved = await _api.saveLlmSettings(
        baseUrl: llm.baseUrl.text.trim(),
        apiKey: llm.apiKeyOrNull,
        model: llm.model.text.trim(),
      );
      llm.apiKey.clear();
      setState(() => _saved = saved);
      if (mounted) snack(context, 'Saved. New messages use ${saved.model}.');
    });
    if (mounted) setState(() => _saving = false);
  }

  @override
  Widget build(BuildContext context) {
    final llm = _llm;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Language model'),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (_error != null) ErrorAlert(_error!),
        Section(
          title: 'Provider',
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
              onPressed: llm == null || _saving ? null : _save,
              child: const Text('Save'),
            ),
          ],
          child: llm == null ? const Center(child: TRSpinner()) : LlmFields(controller: llm, api: _api),
        ),
      ],
    );
  }
}

/// Signed-in apps and browsers.
class DeviceSettings extends StatefulWidget {
  const DeviceSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<DeviceSettings> createState() => _DeviceSettingsState();
}

class _DeviceSettingsState extends State<DeviceSettings> {
  late final CoreApi _api = widget.session.api;
  List<SessionInfo>? _sessions;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() => _guard(widget.session, (e) => setState(() => _error = e), () async {
    final sessions = await _api.sessions();
    if (mounted) setState(() => _sessions = sessions);
  });

  Future<void> _revoke(SessionInfo s) => _guard(widget.session, (e) => setState(() => _error = e), () async {
    await _api.revokeSession(s.id);
    if (s.current) {
      await widget.session.signOut();
      return;
    }
    await _load();
    if (mounted) snack(context, 'Signed out ${s.name}.');
  });

  @override
  Widget build(BuildContext context) {
    final sessions = _sessions;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Devices'),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        if (_error != null) ErrorAlert(_error!),
        Section(
          title: 'Signed-in devices',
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
      ],
    );
  }
}

/// Password and sign out.
class AccountSettings extends StatelessWidget {
  const AccountSettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  Future<void> _changePassword(BuildContext context) async {
    final changed = await showTRDialog<bool>(
      context: context,
      builder: (_) => _PasswordDialog(api: session.api),
    );
    if (changed == true && context.mounted) snack(context, 'Password changed.');
  }

  @override
  Widget build(BuildContext context) {
    return PageBody(
      header: TRPaneHeader(leading: leading, title: const Text('Account'), contentMaxWidth: pageMaxWidth),
      children: [
        Section(
          title: 'Password',
          description: 'One password protects this server. Every app and browser signs in with it.',
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: TRButton(
              appearance: TRAppearance.outline,
              onPressed: () => _changePassword(context),
              leading: const Icon(LucideIcons.keyRound),
              child: const Text('Change password'),
            ),
          ),
        ),
        Section(
          title: 'Sign out',
          description: 'Signs out this device. Other devices stay signed in.',
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: TRButton(
              appearance: TRAppearance.outline,
              intent: TRIntent.danger,
              onPressed: session.signOut,
              leading: const Icon(LucideIcons.logOut),
              child: const Text('Sign out'),
            ),
          ),
        ),
      ],
    );
  }
}

Future<void> _guard(AppSession session, void Function(String) onError, Future<void> Function() f) async {
  try {
    await f();
  } on ApiException catch (e) {
    if (e.unauthorized) {
      await session.unauthorized();
      return;
    }
    onError(e.message);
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
