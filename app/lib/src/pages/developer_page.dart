import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart';
import '../core_client.dart';
import '../device/mobile_preview.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../widgets.dart';

class VersionButton extends StatefulWidget {
  const VersionButton({required this.session, super.key});
  final AppSession session;
  @override
  State<VersionButton> createState() => _VersionButtonState();
}

class _VersionButtonState extends State<VersionButton> {
  final info = PackageInfo.fromPlatform();
  final clock = Stopwatch();
  int taps = 0;
  Future<void> tap() async {
    const id = 'developer-taps';
    final l = context.l10n;
    if (widget.session.developer) {
      snack(context, l.developerAlready, id: id);
      return;
    }
    if (taps == 5) return;
    if (clock.elapsed > const Duration(seconds: 2)) taps = 0;
    clock
      ..reset()
      ..start();
    taps++;
    if (taps < 5) {
      if (taps >= 3) snack(context, l.developerTaps(5 - taps), id: id);
      return;
    }
    try {
      await widget.session.setDeveloper(true);
      if (mounted) snack(context, l.developerEnabled, id: id);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        snack(context, e.message, id: id, error: true);
      }
    } finally {
      taps = 0;
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: info,
    builder: (context, snapshot) => TRNavigationRow(
      leading: const Icon(LucideIcons.tag),
      label: Text(context.l10n.appVersionLabel),
      trailing: TRText(snapshot.data?.version ?? '…', color: TRTextColor.muted),
      disclosure: false,
      onPressed: tap,
    ),
  );
}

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
        Section(
          title: l.developerOptions,
          description: l.developerHint,
          trailing: TRSwitch(
            semanticLabel: l.developerOptions,
            checked: true,
            onCheckedChange: (_) => disable(),
          ),
        ),
        if (widget.session.toggleDemo != null)
          Section(
            title: l.demoTitle,
            description: l.demoHint,
            trailing: TRSwitch(
              semanticLabel: l.demoTitle,
              checked: widget.session.isDemo,
              onCheckedChange: (_) => widget.session.toggleDemo?.call(),
            ),
          ),
        if (supportsMobilePreview)
          Section(
            title: l.safeAreaTitle,
            description: l.safeAreaHint,
            trailing: ValueListenableBuilder(
              valueListenable: widget.session.mobilePreview,
              builder: (context, enabled, _) => TRSwitch(
                semanticLabel: l.safeAreaTitle,
                checked: enabled,
                onCheckedChange: (value) => widget.session.mobilePreview.value = value,
              ),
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
