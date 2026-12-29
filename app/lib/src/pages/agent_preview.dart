import 'dart:convert';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../control_sizes.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../widgets.dart';

class AgentPreviewPage extends StatefulWidget {
  const AgentPreviewPage({super.key, required this.session, required this.id, this.leading});
  final AppSession session;
  final String id;
  final Widget? leading;
  @override
  State<AgentPreviewPage> createState() => _PreviewState();
}

enum _Tab { prompt, tools, skills, excluded }

class _PreviewState extends State<AgentPreviewPage> {
  late Future<AgentPreview> request;
  _Tab tab = _Tab.prompt;
  String query = '';
  @override
  void initState() {
    super.initState();
    reload();
  }

  @override
  void didUpdateWidget(AgentPreviewPage old) {
    super.didUpdateWidget(old);
    if (old.id != widget.id || old.session != widget.session) reload();
  }

  void reload() {
    request = widget.session.agentPreview(widget.id);
    query = '';
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    if (!widget.session.developerActive) return const SizedBox.shrink();
    return FutureBuilder<AgentPreview>(
      future: request,
      builder: (context, snapshot) {
        final waiting = snapshot.connectionState != ConnectionState.done;
        final data = waiting ? null : snapshot.data;
        return SettingsPage(
          pattern: Workspace([
            TRPaneAction(
              label: l.capsuleRefresh,
              icon: LucideIcons.refreshCw,
              iconOnly: true,
              onPressed: waiting ? null : () => setState(reload),
            ),
          ]),
          leading: widget.leading,
          heading: SettingsHeading.secondary(l.agentPreviewTitle, readingColumn: true),
          error: !waiting && snapshot.hasError ? l.commonSomethingWentWrong : null,
          retry: () => setState(reload),
          children: [
            Section(
              title: l.agentPreviewScope,
              description: data?.tokens == null ? null : '${l.agentPreviewTokens}: ${data!.tokens}',
              child: TRTabs.pills(
                value: tab.name,
                uiSize: UnumSize.searchTabs(
                  mobile:
                      TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) ==
                      TRAdaptiveWidthClass.compact,
                ),
                semanticLabel: l.agentPreviewTitle,
                onValueChange: (String value) => setState(() {
                  tab = _Tab.values.byName(value);
                  query = '';
                }),
                tabs: [
                  for (final e in {
                    _Tab.prompt: l.agentPreviewPrompt,
                    _Tab.tools: l.agentPreviewTools,
                    _Tab.skills: l.agentPreviewSkills,
                    _Tab.excluded: l.agentPreviewExcluded,
                  }.entries)
                    TRTabsTab(value: e.key.name, label: e.value),
                ],
              ),
            ),
            if (waiting)
              LoadingRegion(
                child: TRSettingsForm(
                  children: [
                    for (var i = 0; i < 4; i++) const TRDisclosureRow.placeholder(label: LoadingLine(.5)),
                  ],
                ),
              ),
            if (data != null) ...content(l, data),
          ],
        );
      },
    );
  }

  Iterable<Widget> content(AppLocalizations l, AgentPreview data) sync* {
    bool matches(String text) => text.toLowerCase().contains(query);
    String count(String name, int total) => '$name · $total';
    if (tab == _Tab.prompt) {
      if (data.blocks.isNotEmpty) {
        yield Section.list(
          title: count(l.agentPreviewBlocks, data.blocks.length),
          children: [
            for (final b in data.blocks)
              TRDisclosureRow(
                key: ValueKey('block:${b.id}'),
                label: Text(b.id == 'instructions' ? l.agentPreviewInstructions : l.promptBlockName(b.id)),
                summary: b.id.length <= 20 ? Text(b.id) : null,
                defaultOpen: b.id == 'agent',
                content: TRText.selectable(b.text.trim()),
              ),
          ],
        );
      }
      yield TRSettingsForm(
        children: [
          TRDisclosureRow(
            label: Text(l.agentPreviewRaw),
            content: SelectionArea(child: TRCodeBlock.embedded(code: data.prompt, wrap: true)),
          ),
        ],
      );
      return;
    }
    yield TRTextField(
      key: ValueKey(tab),
      label: l.commonSearch,
      onChanged: (s) => setState(() => query = s.trim().toLowerCase()),
    );
    if (tab == _Tab.tools) {
      final tools = data.tools.where((t) => matches('${t.name} ${t.description}')).toList();
      for (final direct in [true, false]) {
        final group = tools.where((t) => t.direct == direct).toList();
        if (group.isEmpty) continue;
        yield Section.list(
          title: count(direct ? l.agentPreviewDirect : l.agentPreviewCatalog, group.length),
          description: direct ? null : l.agentPreviewCatalogHint,
          children: [
            for (final t in group)
              TRDisclosureRow(
                key: ValueKey('tool:${t.name}'),
                label: Text(t.name),
                summary: t.code ? const Text('Code mode') : null,
                description: Text(t.description, maxLines: 2, overflow: TextOverflow.ellipsis),
                content: Builder(
                  builder: (_) => SelectionArea(
                    child: TRFlowColumn.related(
                      children: [
                        Text(t.description),
                        TRCodeBlock.embedded(
                          code: const JsonEncoder.withIndent('  ').convert(t.parameters),
                          language: 'json',
                          wrap: true,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
          ],
        );
      }
      final api = data.bindings.where(matches).toList();
      if (api.isNotEmpty) {
        yield Section(
          title: count(l.agentPreviewBindings, api.length),
          child: TRText.selectable(api.join(' · ')),
        );
      }
      if (tools.isNotEmpty || api.isNotEmpty) return;
    } else if (tab == _Tab.skills) {
      final skills = data.skills.where((s) => matches('${s.name} ${s.description}')).toList();
      if (skills.isNotEmpty) {
        yield Section.list(
          title: count(l.agentPreviewSkills, skills.length),
          description: l.agentPreviewSkillHint,
          children: [
            for (final s in skills)
              TRDisclosureRow(
                key: ValueKey('skill:${s.name}'),
                label: Text(s.name),
                description: Text(s.description),
                summary: Text(switch (s.source) {
                  'system' => l.agentPreviewSource,
                  'agent' => l.agentPreviewAgent,
                  _ => l.agentPreviewUser,
                }),
                content: TRText.selectable(s.body),
              ),
          ],
        );
        return;
      }
    } else {
      final groups = <String, List<String>>{};
      for (final e in data.excluded) {
        if (matches(e.name)) (groups[e.reason] ??= []).add(e.name);
      }
      if (groups.isNotEmpty) {
        yield Section.list(
          title: count(l.agentPreviewExcluded, groups.values.fold<int>(0, (n, g) => n + g.length)),
          description: l.agentPreviewExcludedHint,
          children: [
            for (final g in groups.entries)
              TRDisclosureRow(
                key: ValueKey('excluded:${g.key}'),
                label: Text(switch (g.key) {
                  'policy' => l.agentPreviewPolicy,
                  'context' => l.agentPreviewContext,
                  'dependency' => l.agentPreviewDependency,
                  'disabled' => l.agentPreviewDisabled,
                  _ => g.key,
                }),
                summary: Text('${g.value.length}'),
                content: TRText.selectable(g.value.join('\n')),
              ),
          ],
        );
        return;
      }
    }
    yield Text(l.agentPreviewEmpty);
  }
}
