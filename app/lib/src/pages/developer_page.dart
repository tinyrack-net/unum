import '../queries.dart';
import '../router.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;
import 'system_prompts_page.dart' show promptsCustomized;

import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../chat/browser_viewer.dart';
import '../core_client.dart';
import '../device/mobile_preview.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../widgets.dart';

class DeveloperPage extends StatefulWidget {
  const DeveloperPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<DeveloperPage> createState() => _DeveloperPageState();
}

class _DeveloperPageState extends State<DeveloperPage> {
  List<BrowserProfile>? _profiles;

  /// The selected profile ID.
  String? _profile;
  bool _profilesFailed = false;
  String? _error;
  bool _disabling = false, _opening = false;

  @override
  void initState() {
    super.initState();
    if (widget.session.developerActive) _loadProfiles();
  }

  Future<void> _loadProfiles() async {
    final session = widget.session;
    try {
      final profiles = await session.api.browserProfiles();
      if (!mounted || !session.developerActive) return;
      setState(() {
        _profiles = profiles;
        _profilesFailed = false;
        if (!profiles.any((p) => p.id == _profile)) _profile = null;
      });
    } on ApiException {
      if (mounted) {
        setState(() {
          _profiles = [];
          _profilesFailed = true;
        });
      }
    }
  }

  Future<void> _fail(ApiException e) async {
    if (e.unauthorized) {
      await widget.session.unauthorized();
    } else if (mounted) {
      setState(() => _error = e.message);
    }
  }

  Future<void> _openTab() async {
    final session = widget.session;
    final profile = _profile;
    if (profile == null || _opening || !session.developerActive || session.isDemo) return;
    final api = session.api;
    setState(() {
      _opening = true;
      _error = null;
    });
    var ready = false;
    try {
      ready = await session.renewDiagnostics();
    } on ApiException catch (e) {
      await _fail(e);
    } finally {
      if (mounted) setState(() => _opening = false);
    }
    if (!ready || !mounted) return;
    await showTRViewer<void>(
      context: context,
      builder: (_) => BrowserViewer.direct(api: api, profile: profile),
    );
    if (mounted && session.developerActive) await _loadProfiles();
  }

  /// Only this switch resets prompts. Signing out, changing servers and
  /// expired sessions also end developer mode, but must keep them.
  Future<void> disable() async {
    final session = widget.session;
    if (_disabling || !session.developerActive) return;
    final login = session.config;
    final queries = session.queries;
    bool sameLogin() => session.developerActive && identical(login, session.config);
    setState(() {
      _disabling = true;
      _error = null;
    });
    try {
      final prompts = await queries.fresh(Queries.prompts);
      if (!mounted || !sameLogin()) return;
      if (promptsCustomized(prompts.blocks)) {
        final l = context.l10n;
        final approved = await confirmSettingsDanger(
          context,
          title: l.developerOffTitle,
          action: l.developerOffAction,
          description: l.developerOffWarning,
        );
        if (!approved || !mounted || !sameLogin()) return;
        await queries.resetPrompts();
        // Approved as one action: finish it even if the page closed meanwhile.
        if (!sameLogin()) return;
      }
      await session.setDeveloper(false);
    } on ApiException catch (e) {
      if (identical(login, session.config)) await _fail(e);
    } finally {
      if (mounted) setState(() => _disabling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (!widget.session.developer) return const SizedBox.shrink();
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.developer),
      error: _error,
      children: [
        ValueListenableBuilder(
          valueListenable: widget.session.mobilePreview,
          builder: (context, enabled, _) => TRSettingsGroup(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.developerOptions),
                description: Text(l.developerHint),
                checked: true,
                onChanged: _disabling ? null : (_) => disable(),
              ),
              if (widget.session.toggleDemo != null)
                TRNavigationRow.toggle(
                  label: Text(l.demoTitle),
                  checked: widget.session.isDemo,
                  onChanged: _disabling ? null : (_) => widget.session.toggleDemo?.call(),
                ),
              if (supportsMobilePreview)
                TRNavigationRow.toggle(
                  label: Text(l.safeAreaTitle),
                  description: Text(l.safeAreaHint),
                  checked: enabled,
                  onChanged: (value) => widget.session.mobilePreview.value = value,
                ),
            ],
          ),
        ),
        TRSettingsGroup(
          children: [
            TRNavigationRow(
              label: Text(l.settingsPrompts),
              description: Text(l.promptsHint),
              onPressed: () => context.go(Routes.prompts),
            ),
          ],
        ),
        Section(
          title: l.directBrowser,
          description: l.directBrowserHint,
          child: TRSettingsForm(
            children: [
              if (_profiles == null)
                TRSelect<String>.loading(label: l.browserProfileLabel, loadingLabel: l.demoLoading)
              else if (_profilesFailed)
                SettingsErrorState(l.directBrowserUnavailable, retry: _loadProfiles)
              else
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  label: l.browserProfileLabel,
                  placeholder: _profiles!.isEmpty ? l.browserNoProfiles : l.browserChooseProfile,
                  enabled: _profiles!.isNotEmpty,
                  value: _profile,
                  items: [for (final p in _profiles!) TRSelectItem(value: p.id, label: p.name)],
                  onValueChange: (value) {
                    if (value != null) setState(() => _profile = value);
                  },
                ),
              TRActionGroup(
                alignment: WrapAlignment.end,
                children: [
                  TRButton(
                    intent: AppAction.commit,
                    onPressed: !_disabling && !_opening && !widget.session.isDemo && _profile != null
                        ? _openTab
                        : null,
                    child: Text(l.directBrowserOpen),
                  ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }
}
