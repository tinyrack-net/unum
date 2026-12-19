import 'package:flutter/services.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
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
  String? error;
  Future<void> tap() async {
    if (widget.session.developer || taps == 5) return;
    if (clock.elapsed > const Duration(seconds: 2)) taps = 0;
    clock
      ..reset()
      ..start();
    setState(() {
      taps++;
      error = null;
    });
    if (taps < 5) return;
    try {
      await widget.session.setDeveloper(true);
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else {
        error = e.message;
      }
    } finally {
      if (mounted) setState(() => taps = 0);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(
    future: info,
    builder: (context, snapshot) => Column(
      children: [
        TRNavigationRow(
          leading: const Icon(LucideIcons.tag),
          label: Text(context.l10n.appVersionLabel),
          trailing: TRText(snapshot.data?.version ?? '…', color: TRTextColor.muted),
          disclosure: false,
          onPressed: tap,
        ),
        if (taps == 3 || taps == 4)
          Semantics(liveRegion: true, child: TRText(context.l10n.developerTaps(5 - taps))),
        if (error != null) ErrorAlert(error!),
      ],
    ),
  );
}

class DeveloperPage extends StatefulWidget {
  const DeveloperPage({required this.session, this.leading, this.initialId, super.key});
  final AppSession session;
  final Widget? leading;
  final String? initialId;
  @override
  State<DeveloperPage> createState() => _DeveloperPageState();
}

class _DeveloperPageState extends State<DeveloperPage> {
  String? id, error;
  bool busy = false, preview = false;
  SystemPrompt? prompt;
  int generation = 0;
  @override
  void initState() {
    super.initState();
    select(widget.initialId);
  }

  @override
  void didUpdateWidget(DeveloperPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.initialId != widget.initialId) select(widget.initialId);
  }

  void select(String? value) {
    id = widget.session.conversations?.any((c) => c.id == value) == true ? value : null;
    preview = false;
    prompt = null;
    generation++;
    busy = false;
    if (id != null) load(false);
  }

  Future<void> load(bool current) async {
    final ticket = ++generation;
    setState(() {
      busy = true;
      preview = current;
      prompt = null;
      error = null;
    });
    try {
      final result = await widget.session.api.prompt(id!, preview: current);
      if (ticket == generation) prompt = result;
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (ticket == generation) {
        error = e.message;
      }
    } finally {
      if (mounted && ticket == generation) setState(() => busy = false);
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
    final chats = widget.session.conversations ?? [];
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
        Section(
          title: l.promptInspector,
          description: l.promptInfo,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: TRSpacing.medium,
            children: [
              TRSelect<String>.controlled(
                value: id,
                placeholder: l.promptChoose,
                enabled: chats.isNotEmpty,
                searchable: true,
                items: [for (final c in chats) TRSelectItem(value: c.id, label: c.title)],
                onValueChange: select,
              ),
              if (chats.isEmpty) TRText(l.homeNoConversationsYet),
              if (id != null)
                Wrap(
                  spacing: TRSpacing.small,
                  runSpacing: TRSpacing.small,
                  children: [
                    for (final current in [false, true])
                      TRButton(
                        appearance: preview == current ? TRAppearance.solid : TRAppearance.ghost,
                        onPressed: busy ? null : () => load(current),
                        child: Text(current ? l.promptPreview : l.promptLast),
                      ),
                  ],
                ),
              if (error != null) ErrorAlert(error!),
              if (id != null && !busy && error == null && prompt == null) TRText(l.promptMissing),
            ],
          ),
        ),
        if (prompt case final p?) _PromptView(prompt: p, preview: preview),
      ],
    );
  }
}

class _PromptView extends StatefulWidget {
  const _PromptView({required this.prompt, required this.preview});
  final SystemPrompt prompt;
  final bool preview;
  @override
  State<_PromptView> createState() => _PromptViewState();
}

class _PromptViewState extends State<_PromptView> {
  String query = '';
  String label(AppLocalizations l, String name) => switch (name) {
    'base' => l.promptBase,
    'project' => l.promptProject,
    'devices' => l.settingsDevices,
    'browser' => l.promptBrowser,
    'skills' => l.settingsSkills,
    'mcp' => l.settingsMcp,
    'features' => l.settingsFeatures,
    'schedule' => l.schedulesTitle,
    'custom' => l.customInstructions,
    'delegation' => l.settingsSubagents,
    _ => name,
  };
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final p = widget.prompt;
    final raw = p.raw;
    final matches = query.isEmpty
        ? <RegExpMatch>[]
        : RegExp(RegExp.escape(query), caseSensitive: false, unicode: true).allMatches(raw).toList();
    final spans = <InlineSpan>[];
    int offset = 0;
    for (final m in matches) {
      spans.add(TextSpan(text: raw.substring(offset, m.start)));
      spans.add(
        TextSpan(
          text: m[0],
          style: const TextStyle(
            decoration: TextDecoration.underline,
            fontWeight: FontWeight.bold,
            backgroundColor: Color(0x66ffbe24),
          ),
        ),
      );
      offset = m.end;
    }
    spans.add(TextSpan(text: raw.substring(offset)));
    const mono = TextStyle(fontFamily: 'monospace');
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      spacing: TRSpacing.large,
      children: [
        Section(
          title: widget.preview ? l.promptPreview : l.promptLast,
          description:
              '${p.timestamp.toString().split('.').first} · ${p.model} · ${p.project ?? l.notesGlobal}\n${l.promptStats(p.characters, p.tokens)}',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              for (final s in p.sections)
                TRCollapsible(
                  trigger: Text(label(l, s.name)),
                  content: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      TRIconButton(
                        label: l.commonCopy,
                        icon: const Icon(LucideIcons.copy),
                        onPressed: () => Clipboard.setData(ClipboardData(text: s.text)),
                      ),
                      SelectableText(s.text, style: mono),
                    ],
                  ),
                ),
            ],
          ),
        ),
        Section(
          title: l.promptRaw,
          trailing: TRButton(
            appearance: TRAppearance.ghost,
            onPressed: () => Clipboard.setData(ClipboardData(text: raw)),
            child: Text(l.promptCopyAll),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: TRSpacing.medium,
            children: [
              TRTextField(label: l.commonSearch, onChanged: (v) => setState(() => query = v)),
              if (query.isNotEmpty) TRText(l.promptMatches(matches.length)),
              SelectableText.rich(TextSpan(style: mono, children: spans)),
            ],
          ),
        ),
      ],
    );
  }
}
