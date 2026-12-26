import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/chat_markdown.dart' show CopyIconButton;
import '../command_lane.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart' show Section;

String _name(AppLocalizations l, String group, String id) => l.promptReferenceName('${group}_$id', id);

/// Pages that only read the collection. The last read stays visible while a
/// refresh runs or fails.
mixin _PromptsReader<T extends StatefulWidget>
    on State<T>, CommandLane<T>, SettingsAsyncAction<T>, LiveResources<T> {
  late final queries = actionSession.queries;
  PromptBlocks? data;

  @override
  void initState() {
    super.initState();
    data = queries.peek(Queries.prompts);
    watchResources(actionSession, {'prompts'}, () async {
      if (busy) throw const RetryResource();
      await _load();
      if (error != null) throw const RetryResource();
    });
    _load();
  }

  Future<void> _load() => runRead(() async {
    final latest = await queries.fetch(Queries.prompts);
    if (mounted) data = latest;
  });

  /// An empty group has nothing to show, like one that does not exist.
  PromptReferenceGroup? group(String id) =>
      data?.references.where((g) => g.id == id && g.prompts.isNotEmpty).firstOrNull;
}

/// The kinds of prompts. Only system prompts can be changed.
class PromptsPage extends StatefulWidget {
  const PromptsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<PromptsPage> createState() => _PromptsPageState();
}

class _PromptsPageState extends State<PromptsPage>
    with CommandLane, SettingsAsyncAction, LiveResources, _PromptsReader {
  @override
  AppSession get actionSession => widget.session;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final groups = data?.references.where((g) => g.prompts.isNotEmpty).toList();
    return SettingsPage(
      pattern: const Collection(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(l.settingsPrompts, readingColumn: true),
      error: error,
      retry: retryRead,
      children: [
        if (groups != null || error == null)
          Section(
            title: l.promptEditable,
            child: groups == null
                ? const LoadingRegion(child: LoadingRows(settings: true, description: true, widths: [.4]))
                : TRSettingsGroup(
                    children: [
                      TRNavigationRow(
                        label: Text(l.promptSystem),
                        description: Text(l.promptSystemHint),
                        onPressed: () => context.go(Routes.systemPrompts),
                      ),
                    ],
                  ),
          ),
        if (groups == null ? error == null : groups.isNotEmpty)
          Section(
            title: l.commonReadOnly,
            child: groups == null
                ? const LoadingRegion(
                    child: LoadingRows(settings: true, description: true, widths: [.4, .36, .46, .58, .5]),
                  )
                : TRSettingsGroup(
                    children: [
                      for (final g in groups)
                        TRNavigationRow(
                          label: Text(l.promptReferenceGroup(g.id)),
                          description: Text(l.promptReferenceGroupHint(g.id)),
                          onPressed: () => context.go(Routes.promptGroup(g.id)),
                        ),
                    ],
                  ),
          ),
      ],
    );
  }
}

/// The prompts of one view-only group.
class PromptGroupPage extends StatefulWidget {
  const PromptGroupPage({required this.session, required this.id, this.leading, super.key});
  final AppSession session;
  final String id;
  final Widget? leading;
  @override
  State<PromptGroupPage> createState() => _PromptGroupPageState();
}

class _PromptGroupPageState extends State<PromptGroupPage>
    with CommandLane, SettingsAsyncAction, LiveResources, _PromptsReader {
  @override
  AppSession get actionSession => widget.session;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final current = group(widget.id);
    final missing = data != null && current == null;
    final failure = error ?? (missing ? l.promptMissing : null);
    return SettingsPage(
      pattern: const Collection(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        missing ? l.settingsPrompts : l.promptReferenceGroup(widget.id),
        readingColumn: true,
      ),
      error: failure,
      retry: retryRead,
      children: [
        ...settingsCollection<PromptReference>(
          items: current?.prompts,
          error: failure,
          section: (child) => TRFlowColumn.related(
            children: [
              AppText.support(l.promptReferenceGroupNote(l.promptReferenceGroupHint(widget.id))),
              child,
            ],
          ),
          skeleton: const LoadingRows(settings: true, description: true),
          empty: SettingsEmptyState(l.promptMissing),
          content: (prompts) => [
            TRSettingsGroup(
              children: [
                for (final p in prompts)
                  TRNavigationRow(
                    label: Text(_name(l, widget.id, p.id)),
                    description: Text(l.promptReferenceUse('${widget.id}_${p.id}')),
                    onPressed: () => context.go(Routes.promptReference(widget.id, p.id)),
                  ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}

/// A text the user can read and copy, but not change.
class PromptReferencePage extends StatefulWidget {
  const PromptReferencePage({
    required this.session,
    required this.group,
    required this.id,
    this.leading,
    super.key,
  });
  final AppSession session;
  final String group, id;
  final Widget? leading;
  @override
  State<PromptReferencePage> createState() => _PromptReferencePageState();
}

class _PromptReferencePageState extends State<PromptReferencePage>
    with CommandLane, SettingsAsyncAction, LiveResources, _PromptsReader {
  @override
  AppSession get actionSession => widget.session;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final prompt = group(widget.group)?.prompts.where((p) => p.id == widget.id).firstOrNull;
    final loading = data == null && busy;
    return SettingsPage(
      pattern: const Detail(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        loading || prompt != null ? _name(l, widget.group, widget.id) : l.settingsPrompts,
        readingColumn: true,
      ),
      error: error ?? (data != null && prompt == null ? l.promptMissing : null),
      retry: retryRead,
      children: [
        if (loading)
          LoadingRegion(
            child: TRFlowColumn.pageGroups(
              children: [
                TRSettingsGroup(
                  children: [
                    TRNavigationRow.staticContent(
                      label: Text(l.promptUseLabel),
                      description: const LoadingLine(.5),
                    ),
                  ],
                ),
                Section(
                  title: l.promptContent,
                  trailing: loadingMenu,
                  child: const TRSettingsForm(
                    children: [
                      TRFlowColumn.related(
                        children: [LoadingLine(.9), LoadingLine(.96), LoadingLine(.82), LoadingLine(.6)],
                      ),
                    ],
                  ),
                ),
              ],
            ),
          )
        else if (prompt != null) ...[
          TRSettingsGroup(
            children: [
              TRNavigationRow.staticContent(
                label: Text(l.promptUseLabel),
                description: Text(l.promptReferenceUse('${widget.group}_${widget.id}')),
              ),
            ],
          ),
          Section(
            title: l.promptContent,
            description: prompt.content.contains('{{') ? l.promptReferenceValues('{{ }}') : null,
            trailing: CopyIconButton(text: prompt.content),
            child: TRSettingsForm(children: [TRText.selectable(prompt.content)]),
          ),
        ],
      ],
    );
  }
}
