import '../queries.dart';
import '../router.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;
import 'system_prompts_page.dart' show promptsCustomized;

import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../device/mobile_preview.dart';
import '../l10n/localization.dart';
import '../session.dart';

class DeveloperPage extends StatefulWidget {
  const DeveloperPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<DeveloperPage> createState() => _DeveloperPageState();
}

class _DeveloperPageState extends State<DeveloperPage> {
  String? _error;
  bool _disabling = false;

  Future<void> _fail(ApiException e) async {
    if (e.unauthorized) {
      await widget.session.unauthorized();
    } else if (mounted) {
      setState(() => _error = e.message);
    }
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
      ],
    );
  }
}
