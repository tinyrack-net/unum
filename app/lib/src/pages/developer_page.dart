import '../command_lane.dart';

import 'package:flutter/services.dart';

import '../live_resources.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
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

class _DeveloperPageState extends State<DeveloperPage> with CommandLane, SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  String? prompt;
  List<String>? _profiles;
  String _profile = 'default';

  Future<void> _loadProfiles() async {
    final session = widget.session;
    try {
      final profiles = await session.api.browserProfiles();
      if (!mounted || !session.canPreviewPrompt) return;
      setState(() {
        _profiles = profiles.map((p) => p.name).toList();
        if (!_profiles!.contains(_profile)) _profile = 'default';
      });
    } on ApiException {
      if (mounted) setState(() => _profiles = []);
    }
  }

  Future<void> _openTab() async {
    if (!widget.session.canPreviewPrompt || widget.session.isDemo) return;
    final api = widget.session.api;
    final profile = _profile;
    await showTRViewer<void>(
      context: context,
      builder: (_) => BrowserViewer.direct(api: api, profile: profile),
    );
    if (mounted && widget.session.canPreviewPrompt) await _loadProfiles();
  }

  String? _disableError;
  bool _disabling = false;
  @override
  void initState() {
    super.initState();
    if (!widget.session.canPreviewPrompt) return;
    _loadProfiles();
    prompt = widget.session.cachedPrompt;
    watchResources(
      widget.session,
      {'instructions', 'skills', 'mcp', 'settings', 'envs', 'policy', 'capsules', 'schedules', 'providers'},
      () async {
        if (!widget.session.canPreviewPrompt) return;
        if (busy) throw const RetryResource();
        await load();
        if (error != null) throw const RetryResource();
      },
    );
    load();
  }

  Future<void> load() => runRead(() async {
    if (widget.session.canPreviewPrompt) prompt = await widget.session.previewPrompt();
  });

  Future<void> copy(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) {
        TRToast.show(context, message: context.l10n.chatCopied, variant: TRStatusVariant.success);
      }
    } on PlatformException {
      if (mounted) {
        TRToast.show(context, message: context.l10n.copyFailed, variant: TRStatusVariant.danger);
      }
    }
  }

  Future<void> disable() async {
    if (_disabling || !widget.session.canPreviewPrompt) return;
    setState(() {
      _disabling = true;
      _disableError = null;
    });
    try {
      await widget.session.setDeveloper(false);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => _disableError = e.message);
      }
    } finally {
      if (mounted) setState(() => _disabling = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final text = prompt;
    if (!widget.session.developer) return const SizedBox.shrink();
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.developer),
      error: _disableError,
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
                  onChanged: (_) => widget.session.toggleDemo?.call(),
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
        Section(
          title: l.directBrowser,
          description: l.directBrowserHint,
          child: TRSettingsForm(
            children: [
              if (_profiles == null)
                TRSelect<String>.loading(label: l.browserProfileLabel, loadingLabel: l.demoLoading)
              else if (_profiles!.isEmpty)
                SettingsErrorState(l.directBrowserUnavailable, retry: _loadProfiles)
              else
                TRSelect<String>.controlled(
                  presentation: TRSelectPresentation.adaptive(context),
                  label: l.browserProfileLabel,
                  value: _profile,
                  items: [for (final name in _profiles!) TRSelectItem(value: name, label: name)],
                  onValueChange: (value) {
                    if (value != null) setState(() => _profile = value);
                  },
                ),
              TRActionGroup(
                alignment: WrapAlignment.end,
                children: [
                  TRButton(
                    intent: AppAction.commit,
                    onPressed:
                        !_disabling && !widget.session.isDemo && (_profiles?.contains(_profile) ?? false)
                        ? _openTab
                        : null,
                    child: Text(l.directBrowserOpen),
                  ),
                ],
              ),
            ],
          ),
        ),
        Section(
          title: l.promptInspector,
          description: l.promptInfo,
          trailing: text == null
              ? null
              : TRIconButton(
                  label: l.commonCopy,
                  icon: const Icon(LucideIcons.copy),
                  onPressed: busy || error != null ? null : () => copy(text),
                ),
          child: TRSettingsForm(
            children: [
              if (error != null) SettingsErrorState(error!, retry: retryRead),
              if (busy && text == null) Center(child: TRSpinner(label: l.homeLoadingPage)),
              if (text != null) SelectionArea(child: ChatMarkdown(text)),
            ],
          ),
        ),
      ],
    );
  }
}
