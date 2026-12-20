import 'package:flutter/services.dart';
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

class _DeveloperPageState extends State<DeveloperPage> {
  String? prompt, error;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    if (widget.session.developer) load();
  }

  Future<void> load() async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      final result = await widget.session.api.previewPrompt();
      if (mounted) prompt = result;
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        error = e.message;
      }
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  Future<void> copy(String text) async {
    try {
      await Clipboard.setData(ClipboardData(text: text));
      if (mounted) snack(context, context.l10n.chatCopied);
    } on PlatformException {
      if (mounted) snack(context, context.l10n.copyFailed, error: true);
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
    if (!widget.session.developer) return const SizedBox.shrink();
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(l.developerOptions),
        contentMaxWidth: pageMaxWidth,
      ),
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
          trailing: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              TRIconButton(
                label: l.promptRefresh,
                icon: const Icon(LucideIcons.refreshCw),
                onPressed: busy ? null : load,
              ),
              if (prompt case final text?)
                TRIconButton(
                  label: l.commonCopy,
                  icon: const Icon(LucideIcons.copy),
                  onPressed: () => copy(text),
                ),
            ],
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: TRSpacing.medium,
            children: [
              if (error != null) ErrorAlert(error!),
              if (busy) const Center(child: TRSpinner()),
              if (prompt case final text?) SelectionArea(child: ChatMarkdown(text)),
            ],
          ),
        ),
      ],
    );
  }
}
