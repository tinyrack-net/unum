import '../product_layout.dart' show AppGap;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:uuid/uuid.dart';

import '../code_highlighter.dart';
import '../command_lane.dart';
import '../control_sizes.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../loading.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';

/// Order of the built-in blocks on a fresh server. The API reports only the
/// current order, so a reset needs it; ids from newer servers follow these.
const _defaultOrder = [
  'base',
  'tools',
  'background',
  'unattended',
  'delegated',
  'browser',
  'notes',
  'agent',
  'instruction_editing',
  'chats',
  'schedules',
  'skills',
  'project',
];

/// Built-ins return to their default order, text and state. Custom blocks
/// follow them, unchanged and in their current relative order.
List<PromptBlock> resetPromptBlocks(List<PromptBlock> blocks) {
  final builtIn = {
    for (final b in blocks)
      if (!b.custom) b.id: b.restored,
  };
  return [
    for (final id in _defaultOrder) ?builtIn.remove(id),
    ...builtIn.values,
    ...blocks.where((b) => b.custom),
  ];
}

/// Whether turning developer options off would discard anything.
bool promptsCustomized(List<PromptBlock> blocks) =>
    blocks.any((b) => b.custom || b.edited || !b.enabled) ||
    !listEquals([for (final b in resetPromptBlocks(blocks)) b.id], [for (final b in blocks) b.id]);

String _name(AppLocalizations l, PromptBlock b) => b.custom ? b.name ?? '' : l.promptBlockName(b.id);

String _condition(AppLocalizations l, PromptBlock b) =>
    l.promptCondition(b.custom || b.kind == 'fixed' ? 'always' : b.id);

class SystemPromptsPage extends StatefulWidget {
  const SystemPromptsPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<SystemPromptsPage> createState() => _SystemPromptsPageState();
}

class _SystemPromptsPageState extends State<SystemPromptsPage>
    with CommandLane, SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final queries = widget.session.queries;

  /// Last state confirmed by the server, and the optimistic state on screen.
  PromptBlocks? saved;
  List<PromptBlock>? blocks;
  static const _write = 'write';
  final _rows = <String, FocusNode>{};
  final _list = GlobalKey<SliverReorderableListState>();

  @override
  void initState() {
    super.initState();
    queries.promptRevision.addListener(_updated);
    if (queries.peek(Queries.prompts) case final cached?) _restore(cached);
    watchResources(widget.session, {'prompts'}, () async {
      if (commandBusy) throw const RetryResource();
      final previous = saved;
      final latest = await queries.fresh(Queries.prompts);
      if (!mounted) return;
      if (commandBusy || saved != previous) throw const RetryResource();
      setState(() => _restore(latest));
    });
    _load();
  }

  void _updated() {
    if (commandActive(_write)) return;
    if (queries.currentPrompts case final data?) setState(() => _restore(data));
  }

  @override
  void dispose() {
    queries.promptRevision.removeListener(_updated);
    for (final node in _rows.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _restore(PromptBlocks data) {
    saved = data;
    error = null;
    _show(data.blocks);
  }

  void _show(List<PromptBlock> next) {
    // A drag holds row indexes, which mean something else in another order.
    if (!listEquals([...?blocks?.map((b) => b.id)], [for (final b in next) b.id])) {
      _list.currentState?.cancelReorder();
    }
    blocks = next;
  }

  Future<void> _load() => runRead(() async {
    final previous = saved;
    final data = await queries.fetch(Queries.prompts);
    if (mounted && saved == previous && !commandActive(_write)) _restore(data);
  });

  /// The list already returned to the saved order when this is shown.
  String? _saveError;

  /// Show the change at once. Changes made during a save are sent together
  /// afterwards; a failure returns to the last confirmed state.
  Future<void> _apply(List<PromptBlock> next) async {
    setState(() {
      blocks = next;
      _saveError = null;
    });
    if (commandActive(_write)) return;
    await runCommand(key: _write, () async {
      try {
        while (true) {
          final sent = blocks!;
          final result = await queries.savePrompts(PromptBlocks(revision: saved!.revision, blocks: sent));
          saved = result;
          if (!identical(blocks, sent)) continue;
          _show(result.blocks);
          return;
        }
      } on ApiException catch (e) {
        _show(saved!.blocks);
        if (e.unauthorized) return widget.session.unauthorized();
        if (e.status == 409) return _reload();
        if (mounted) _saveError = e.message;
      }
    });
  }

  Future<void> _reload() async {
    try {
      final latest = await queries.fresh(Queries.prompts);
      if (!mounted) return;
      _restore(latest);
      TRToast.show(context, message: context.l10n.promptConflict, variant: TRStatusVariant.warning);
    } on ApiException catch (e) {
      if (e.unauthorized) return widget.session.unauthorized();
      if (mounted) readFailed(e.message, _load);
    }
  }

  void _move(int from, int to, {bool refocus = false}) {
    final next = [...blocks!];
    final block = next.removeAt(from);
    next.insert(to, block);
    _apply(next);
    if (!refocus) return;
    // The list rebuilds a moved row, so return keyboard focus to it.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _rows[block.id]?.traversalDescendants.lastOrNull?.requestFocus();
    });
  }

  Future<void> _reset() async {
    final l = context.l10n;
    final approved = await confirmSettingsDanger(
      context,
      title: l.promptResetAllTitle,
      action: l.promptResetAction,
      description: l.promptResetAllWarning,
    );
    if (approved && mounted) await _apply(resetPromptBlocks(blocks!));
  }

  KeyEventResult _key(KeyEvent event, int index) {
    if (event is! KeyDownEvent || !HardwareKeyboard.instance.isAltPressed) return KeyEventResult.ignored;
    final to = switch (event.logicalKey) {
      LogicalKeyboardKey.pageUp => index - 1,
      LogicalKeyboardKey.pageDown => index + 1,
      _ => null,
    };
    if (to == null) return KeyEventResult.ignored;
    if (to >= 0 && to < blocks!.length) _move(index, to, refocus: true);
    return KeyEventResult.handled;
  }

  Widget _card(BuildContext context, PromptBlock b, int index) {
    final l = context.l10n;
    final name = _name(l, b);
    return TRSettingsGroup(
      children: [
        TRNavigationRow(
          reorderHandle: (index: index, label: l.promptReorder(name), uiSize: UnumSize.secondary(context)),
          label: Text(name),
          description: Text(
            [
              l.promptKind(b.kind),
              _condition(l, b),
              if (b.edited) l.promptEdited,
              if (!b.enabled) l.mcpOff,
            ].join(' · '),
          ),
          disclosure: false,
          trailing: TRSwitch(
            checked: b.enabled,
            semanticLabel: l.commonUse(name),
            onCheckedChange: (v) =>
                _apply([for (final x in blocks!) x.id == b.id ? x.change(enabled: v) : x]),
          ),
          onPressed: () => Routes.openChild(context, Uri.encodeComponent(b.id)),
        ),
      ],
    );
  }

  Widget _row(BuildContext context, int index) {
    final b = blocks![index];
    return Padding(
      key: ValueKey(b.id),
      padding: index + 1 < blocks!.length
          ? EdgeInsets.only(bottom: AppGap.of(context).heading)
          : EdgeInsets.zero,
      child: Focus(
        focusNode: _rows.putIfAbsent(b.id, FocusNode.new),
        canRequestFocus: false,
        onKeyEvent: (_, event) => _key(event, index),
        child: _card(context, b, index),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final rows = blocks;
    final full = (rows ?? const []).where((b) => b.custom).length >= PromptBlock.customLimit;
    final create = CollectionCreate(
      l.promptAdd,
      rows == null || full ? null : () => Routes.openChild(context, 'new'),
    );
    // A failed refresh belongs above the rows, not in the footer below them.
    final failure = rows == null ? error : null;
    return SettingsPage(
      pattern: Collection(create: create),
      heading: SettingsHeading.secondary(l.promptSystem, readingColumn: true),
      leading: widget.leading,
      error: failure,
      retry: retryRead,
      collection: rows == null
          ? null
          : SliverMainAxisGroup(
              slivers: [
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.only(bottom: AppGap.of(context).heading),
                    child: TRFlowColumn.pageGroups(
                      children: [
                        if (error case final message?) SettingsErrorState(message, retry: retryRead),
                        if (_saveError case final message?) InlineError(message),
                        AppText.support(l.promptOrderHint),
                      ],
                    ),
                  ),
                ),
                SliverReorderableList(
                  key: _list,
                  itemCount: rows.length,
                  itemBuilder: _row,
                  proxyDecorator: (_, index, _) => TRSurface.overlay(
                    child: Align(
                      alignment: Alignment.topCenter,
                      child: TRSurface.lifted(card: true, child: _card(context, blocks![index], index)),
                    ),
                  ),
                  onReorderItem: _move,
                ),
                SliverToBoxAdapter(
                  child: Padding(
                    padding: EdgeInsets.only(top: AppGap.of(context).group),
                    child: TRSettingsGroup(
                      children: [
                        settingsDangerRow(
                          label: l.promptResetAll,
                          description: l.promptResetAllHint,
                          busy: commandActive(_write),
                          dirty: false,
                          onPressed: _reset,
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
      children: [
        ...settingsCollection<PromptBlock>(
          items: rows,
          error: failure,
          section: (child) => TRFlowColumn.related(children: [AppText.support(l.promptOrderHint), child]),
          skeleton: TRFlowColumn.related(
            children: [
              for (final width in [.4, .58, .46, .52, .36])
                TRSettingsGroup(
                  children: [
                    TRNavigationRow(
                      reorderHandle: (index: 0, label: '', uiSize: UnumSize.secondary(context)),
                      label: LoadingLine(width),
                      description: LoadingLine(1 - width / 2),
                      disclosure: false,
                      trailing: loadingSwitch,
                    ),
                  ],
                ),
            ],
          ),
          empty: create.empty(),
          content: (_) => const [], // Loaded rows live in the reorderable sliver.
        ),
      ],
    );
  }
}

/// One block. The whole ordered collection shares a revision, so a background
/// read never merges into a draft.
class PromptEditor extends StatefulWidget {
  const PromptEditor({required this.session, required this.id, this.leading, super.key});
  final AppSession session;

  /// `new` for a new custom block.
  final String id;
  final Widget? leading;
  @override
  State<PromptEditor> createState() => _PromptEditorState();
}

class _PromptEditorState extends State<PromptEditor>
    with CommandLane, SettingsAsyncAction, SettingsEditorController, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final queries = widget.session.queries;
  final name = TextEditingController(), content = TextEditingController();
  final inputFocus = FocusNode();
  PromptBlocks? saved;
  PromptBlock? original;
  bool enabled = true, writing = false;
  late final String newId = const Uuid().v4();
  bool get creating => widget.id == 'new';

  @override
  bool get saving => writing;
  @override
  bool get dirty {
    final b = original;
    return b != null &&
        (enabled != b.enabled ||
            content.text != b.content ||
            b.custom && name.text.trim() != (b.name ?? '').trim());
  }

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.prompt);
    if (queries.peek(Queries.prompts) case final cached?) restore(cached);
    watchResources(widget.session, {'prompts'}, () async {
      if (busy || dirty || ModalRoute.isCurrentOf(context) == false) throw const RetryResource();
      final previous = saved;
      final latest = await queries.fresh(Queries.prompts);
      if (!mounted) return;
      if (busy || dirty || saved != previous || ModalRoute.isCurrentOf(context) == false) {
        throw const RetryResource();
      }
      setState(() => restore(latest));
    });
    load();
  }

  @override
  void dispose() {
    inputFocus.dispose();
    name.dispose();
    content.dispose();
    super.dispose();
  }

  void restore(PromptBlocks data) {
    saved = data;
    error = null;
    final b = original = creating
        ? PromptBlock(id: newId, kind: 'custom', name: '')
        : data.blocks.where((b) => b.id == widget.id).firstOrNull;
    if (b == null) return;
    enabled = b.enabled;
    if (name.text != (b.name ?? '')) name.text = b.name ?? '';
    // Reassigning equal text would drop the caret.
    if (content.text != b.content) content.text = b.content;
  }

  Future<void> load() => runRead(() async {
    final previous = saved;
    final data = await queries.fetch(Queries.prompts);
    if (mounted && saved == previous && !dirty) restore(data);
  });

  static final _instructions = RegExp(r'\{\{\s*project_instructions\s*\}\}');
  bool get _dropsInstructions =>
      original!.id == 'project' &&
      original!.content.contains(_instructions) &&
      !content.text.contains(_instructions);

  Future<void> save() async {
    final l = context.l10n;
    if (busy) return;
    if (_dropsInstructions) {
      final approved = await confirmSettingsDanger(
        context,
        title: l.promptDropTitle,
        action: l.promptDropAction,
        description: l.promptDropWarning,
      );
      if (!approved || !mounted) return;
    }
    await write();
  }

  Future<void> write({bool remove = false}) async {
    if (busy || writing) return;
    final data = saved!, b = original!;
    final next = b.change(name: name.text.trim(), enabled: enabled, content: content.text);
    final value = PromptBlocks(
      revision: data.revision,
      blocks: [
        for (final x in data.blocks)
          if (x.id != b.id) x else if (!remove) next,
        if (creating) next,
      ],
    );
    writing = true;
    var success = false;
    await run(() async {
      final PromptBlocks result;
      try {
        result = await queries.savePrompts(value);
      } on ApiException catch (e) {
        if (e.status != 409) rethrow;
        if (mounted) error = context.l10n.draftConflict;
        return;
      }
      if (!mounted) return;
      if (!remove && !creating) restore(result);
      success = true;
    });
    if (!mounted) return;
    setState(() => writing = false);
    if (!success) return;
    if (remove || creating) {
      releaseDraft();
      if (ModalRoute.isCurrentOf(context) == true) {
        context.pop();
      }
    } else {
      TRToast.show(context, message: context.l10n.instructionsSaved, variant: TRStatusVariant.success);
    }
  }

  @override
  Future<bool> confirmExit() async {
    final refocus = dirty && !saving && (inputFocus.hasFocus || content.text != original?.content);
    final leave = await super.confirmExit();
    if (!leave && refocus && mounted && !saving && ModalRoute.isCurrentOf(context) == true) {
      inputFocus.requestFocus();
    }
    return leave;
  }

  void _insert(String variable) {
    final token = '{{$variable}}';
    final value = content.value;
    final range = value.selection.isValid
        ? value.selection
        : TextSelection.collapsed(offset: value.text.length);
    setState(() {
      content.value = TextEditingValue(
        text: value.text.replaceRange(range.start, range.end, token),
        selection: TextSelection.collapsed(offset: range.start + token.length),
      );
    });
    inputFocus.requestFocus();
  }

  (String, String)? _compared;
  String _comparison = '';
  String _compare(String before, String after) {
    if (_compared != (before, after)) {
      _compared = (before, after);
      _comparison = comparePrompts(before, after);
    }
    return _comparison;
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final b = original;
    final loading = saved == null && busy;
    final custom = b?.custom ?? creating;
    final count = content.text.runes.length;
    final nameTooLong = name.text.trim().runes.length > PromptBlock.nameLimit;
    final invalid =
        count > PromptBlock.contentLimit ||
        custom && (nameTooLong || name.text.trim().isEmpty || content.text.trim().isEmpty);
    final notice = b == null || custom ? '' : l.promptNotice(b.id);
    final base = b?.defaultContent;
    final edited = base != null && content.text != base;
    const lines = 8;
    Widget form(List<Widget> rows) {
      final group = TRSettingsForm(children: rows);
      return loading ? LoadingRegion(child: group) : group;
    }

    return SettingsPage(
      pattern: Editing(
        dirty: dirty,
        valid: !invalid,
        label: l.commonSave,
        busy: saving,
        save: busy || invalid || !dirty ? null : save,
      ),
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        creating
            ? l.promptAdd
            : b == null
            ? l.promptSystem
            : _name(l, b),
        readingColumn: true,
      ),
      error: error ?? (saved != null && b == null ? l.promptMissing : null),
      retry: retryRead,
      children: [
        if (b != null && b.defaultChanged)
          TRAlert(
            variant: TRStatusVariant.info,
            icon: const Icon(LucideIcons.info),
            title: Text(l.promptDefaultChanged),
            description: Text(l.promptDefaultChangedHint),
          ),
        if (loading || b != null) ...[
          TRFlowColumn.related(
            children: [
              form([
                if (custom)
                  TRTextField(
                    inlineValue: true,
                    label: l.commonName,
                    controller: name,
                    placeholder: l.promptNameExample,
                    textInputAction: TextInputAction.next,
                    enabled: !saving,
                    errorText: nameTooLong ? l.promptNameLimit(PromptBlock.nameLimit) : null,
                    onChanged: (_) => setState(() {}),
                  ),
                TRNavigationRow.staticContent(
                  label: Text(l.promptConditionLabel),
                  description: b == null ? const LoadingLine(.4) : Text(_condition(l, b)),
                ),
                // Last, so the notice about turning it off sits right below.
                if (loading)
                  TRNavigationRow.staticContent(label: Text(l.promptEnable), trailing: loadingSwitch)
                else
                  TRNavigationRow.toggle(
                    label: Text(l.promptEnable),
                    checked: enabled,
                    onChanged: saving ? null : (v) => setState(() => enabled = v),
                  ),
              ]),
              if (notice.isNotEmpty) enabled ? AppText.support(notice) : AppText.warning(notice),
            ],
          ),
          form([
            if (loading)
              LoadingField.input(
                label: l.promptContent,
                lines: lines,
                helperText: '0 / ${PromptBlock.contentLimit}',
              )
            else
              TRTextField(
                label: l.promptContent,
                controller: content,
                focusNode: inputFocus,
                enabled: !saving,
                placeholder: custom ? l.promptContentExample : null,
                minLines: lines,
                maxLines: null,
                helperText: '$count / ${PromptBlock.contentLimit}',
                errorText: count > PromptBlock.contentLimit
                    ? '${l.promptContentLimit(PromptBlock.contentLimit)} · $count / ${PromptBlock.contentLimit}'
                    : null,
                onChanged: (_) => setState(() {}),
              ),
          ]),
          if (b != null && b.variables.isNotEmpty)
            // Keep the caret and the keyboard while choosing a variable.
            TextFieldTapRegion(
              child: Section(
                title: l.promptVariables,
                description: l.promptVariablesHint('{{#if …}} … {{/if}}'),
                child: TRSettingsGroup(
                  children: [
                    for (final v in b.variables)
                      TRNavigationRow(
                        label: Text(l.promptVariable(v)),
                        description: Text('{{$v}}'),
                        disclosure: false,
                        onPressed: saving ? null : () => _insert(v),
                      ),
                  ],
                ),
              ),
            ),
          if (base != null)
            Section(
              title: l.commonDefault,
              child: TRSettingsForm(
                children: [
                  if (edited)
                    TRDisclosureRow(
                      label: Text(l.promptCompare),
                      description: Text(l.promptCompareLegend),
                      content: SelectionArea(
                        child: TRCodeBlock.embedded(
                          code: _compare(base, content.text),
                          language: 'diff',
                          highlighter: codeHighlighter(context.tinyrackTheme),
                          wrap: true,
                        ),
                      ),
                    ),
                  TRNavigationRow(
                    label: Text(l.promptRestore),
                    description: Text(l.promptRestoreHint),
                    disclosure: false,
                    onPressed: saving || !edited ? null : () => setState(() => content.text = base),
                  ),
                ],
              ),
            ),
          if (custom && !creating && b != null)
            TRSettingsGroup(
              children: [
                settingsDangerRow(
                  label: l.commonDelete,
                  busy: busy,
                  dirty: dirty,
                  onPressed: busy
                      ? null
                      : () async {
                          if (await confirmSettingsDanger(
                                context,
                                title: l.commonDeletePrompt(b.name ?? ''),
                                action: l.commonDelete,
                              ) &&
                              mounted) {
                            await write(remove: true);
                          }
                        },
                ),
              ],
            ),
        ],
      ],
    );
  }
}

/// Line diff from the default to the draft, in unified diff notation.
String comparePrompts(String before, String after) {
  final a = before.split('\n'), b = after.split('\n');
  var head = 0;
  while (head < a.length && head < b.length && a[head] == b[head]) {
    head++;
  }
  var tail = 0;
  while (tail < a.length - head &&
      tail < b.length - head &&
      a[a.length - 1 - tail] == b[b.length - 1 - tail]) {
    tail++;
  }
  final x = a.sublist(head, a.length - tail), y = b.sublist(head, b.length - tail);
  final out = [for (final line in a.take(head)) ' $line'];
  if (x.length * y.length > 250000) {
    out
      ..addAll(x.map((line) => '-$line'))
      ..addAll(y.map((line) => '+$line'));
  } else {
    // common[i][j]: longest shared subsequence of x[i..] and y[j..].
    final common = List.generate(x.length + 1, (_) => List.filled(y.length + 1, 0));
    for (var i = x.length - 1; i >= 0; i--) {
      for (var j = y.length - 1; j >= 0; j--) {
        common[i][j] = x[i] == y[j]
            ? common[i + 1][j + 1] + 1
            : common[i + 1][j] >= common[i][j + 1]
            ? common[i + 1][j]
            : common[i][j + 1];
      }
    }
    var i = 0, j = 0;
    while (i < x.length || j < y.length) {
      if (i < x.length && j < y.length && x[i] == y[j]) {
        out.add(' ${x[i++]}');
        j++;
      } else if (j == y.length || i < x.length && common[i + 1][j] >= common[i][j + 1]) {
        out.add('-${x[i++]}');
      } else {
        out.add('+${y[j++]}');
      }
    }
  }
  out.addAll([for (final line in a.skip(a.length - tail)) ' $line']);
  return out.join('\n');
}
