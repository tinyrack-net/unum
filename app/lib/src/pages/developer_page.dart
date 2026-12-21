import 'package:flutter/services.dart';

import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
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

class _DeveloperPageState extends State<DeveloperPage> with SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  static final _preview = Query((api) => api.previewPrompt());
  String? prompt;
  @override
  void initState() {
    super.initState();
    if (!widget.session.developer) return;
    prompt = widget.session.queries.peek(_preview);
    watchResources(
      widget.session,
      {'instructions', 'skills', 'mcp', 'settings', 'envs', 'policy', 'capsules', 'schedules', 'providers'},
      () async {
        if (!widget.session.developer) return;
        if (busy) throw const RetryResource();
        await load();
        if (error != null) throw const RetryResource();
      },
    );
    load();
  }

  Future<void> load() => run(() async {
    prompt = await widget.session.queries.fetch(_preview);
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
    try {
      await widget.session.setDeveloper(false);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => error = e.message);
      }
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
      children: [
        ValueListenableBuilder(
          valueListenable: widget.session.mobilePreview,
          builder: (context, enabled, _) => TRSettingsGroup(
            children: [
              TRNavigationRow.toggle(
                label: Text(l.developerOptions),
                description: Text(l.developerHint),
                checked: true,
                onChanged: (_) => disable(),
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
              if (error != null) SettingsErrorState(error!, retry: load),
              if (busy && text == null) const Center(child: TRSpinner()),
              if (text != null) SelectionArea(child: ChatMarkdown(text)),
            ],
          ),
        ),
      ],
    );
  }
}
