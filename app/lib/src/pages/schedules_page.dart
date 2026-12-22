import '../command_lane.dart';
import '../action_roles.dart';
import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:intl/intl.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'dart:convert';

import 'package:flutter_timezone/flutter_timezone.dart';
import 'package:go_router/go_router.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';

import '../router.dart';
import '../session.dart';
import '../loading.dart';
import '../text_roles.dart';
import '../widgets.dart';

part 'schedule_editor.dart';

List<String> get _week => [
  currentMessages.weekdayMon,
  currentMessages.weekdayTue,
  currentMessages.weekdayWed,
  currentMessages.weekdayThu,
  currentMessages.weekdayFri,
  currentMessages.weekdaySat,
  currentMessages.weekdaySun,
];
Map<String, String> get _frequencies => {
  'once': currentMessages.frequencyOnce,
  'interval': currentMessages.frequencyInterval,
  'daily': currentMessages.frequencyDaily,
  'weekly': currentMessages.frequencyWeekly,
  'monthly': currentMessages.frequencyMonthly,
};

String _local(int t) =>
    DateFormat.yMd(currentMessages.localeName).add_jm().format(DateTime.fromMillisecondsSinceEpoch(t * 1000));
String _state(String s) => currentMessages.statusLabel(s);
String scheduleDescription(ScheduleJson t) {
  final when = switch (t['frequency']) {
    'once' => t['date'],
    'interval' => currentMessages.scheduleEvery((t['minutes']).toString(), (t['date']).toString()),
    'weekly' => (t['weekdays'] as List).cast<int>().map((n) => _week[n - 1]).join(', '),
    'monthly' =>
      t['last_day'] == true
          ? currentMessages.scheduleMonthEnd
          : currentMessages.scheduleMonthlyOn((t['date'].toString().split('-').last).toString()),
    _ => currentMessages.frequencyDaily,
  };
  return '$when · ${t['time']} ${t['timezone']}';
}

Widget _select(
  BuildContext context,
  String label,
  String value,
  Map<String, String> choices,
  ValueChanged<String> change, {
  bool enabled = true,
}) => TRSelect<String>.controlled(
  label: label,
  enabled: enabled,
  presentation: TRSelectPresentation.adaptive(context),
  value: value,
  items: [for (final entry in choices.entries) TRSelectItem(value: entry.key, label: entry.value)],
  onValueChange: (v) {
    if (v != null && v != value) change(v);
  },
);

enum ScheduleEditor { create, edit, duplicate }

class SchedulesPage extends StatelessWidget {
  const SchedulesPage({
    required this.session,
    this.leading,
    this.id,
    this.editor,
    this.viewer = false,
    super.key,
  });
  final bool viewer;
  final String? id;
  final ScheduleEditor? editor;
  final AppSession session;
  final Widget? leading;
  @override
  Widget build(BuildContext context) =>
      _SchedulesView(key: ValueKey((session, id, editor, viewer)), page: this);
}

// Scope in-flight requests and retry callbacks to a single selection.
class _SchedulesView extends StatefulWidget {
  const _SchedulesView({required this.page, required super.key});
  final SchedulesPage page;
  @override
  State<_SchedulesView> createState() => _SchedulesState();
}

class _RunHistory {
  final rows = <String, ScheduleRun>{};
  int offset = 0;
  bool more = false;
  void add(List<ScheduleRun> page) {
    for (final run in page) {
      rows[run.id] = run;
    }
    offset += page.length;
    more = page.length == 30;
  }
}

class _SchedulesState extends State<_SchedulesView>
    with LiveResources, ReloadOnReturn, CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.page.session;
  @override
  void reload() {
    if (!editing) _reloadRead();
  }

  Future<void> _reloadRead() => runRead(load);

  String? get selected => widget.page.id;
  bool get editing => widget.page.editor != null;
  late final api = widget.page.session.api;
  ScheduleIndex? index;
  String filter = 'all';
  final search = TextEditingController();
  bool searching = false;
  @override
  void dispose() {
    search.dispose();
    super.dispose();
  }

  // The server paginates by sequence offset. Insertions between requests
  // can repeat IDs; the cursor counts raw rows, not distinct rendered rows.
  final _expanded = <String>{};
  _RunHistory _runs = _RunHistory();
  Query<List<ScheduleRun>> _history(String id) =>
      widget.page.session.queries.key(('schedules', id), (api) => api.scheduleHistory(id, 0));
  var _editor = GlobalKey<_EditorState>();
  bool get _protectDraft => _editor.currentState?.dirty == true || _editor.currentState?.saving == true;
  ScheduledTask? get task => index?.tasks.where((t) => t.id == selected).firstOrNull;
  int _revision = 0;
  bool _changing = false;
  bool historyReady = false, appending = false;
  @override
  void initState() {
    super.initState();
    if (widget.page.editor == ScheduleEditor.create) return;
    final queries = widget.page.session.queries;
    index = queries.peek(Queries.schedules);
    if (!editing && selected != null) {
      final cached = queries.peek(_history(selected!));
      if (cached != null) {
        historyReady = true;
        _runs.add(cached);
      }
    }
    _reloadRead();
    watchResources(widget.page.session, {'schedules'}, () async {
      if (busy) throw const RetryResource();
      if (_protectDraft) throw const RetryResource();
      final revision = _revision;
      try {
        await load(background: true);
      } on ApiException catch (e) {
        if (mounted && !busy && revision == _revision && error == null) {
          setState(() => readFailed(e.message, _reloadRead));
        }
        rethrow;
      }
    });
  }

  @override
  void settled() {
    _revision++;
    appending = false;
  }

  Future<void> load({bool background = false}) async {
    if (!mounted) return;
    final id = selected;
    final revision = _revision;
    void check() {
      if (background && (busy || revision != _revision || id != selected)) throw const RetryResource();
    }

    if (!background) _changing = false;
    final next = background
        ? await widget.page.session.queries.fresh(Queries.schedules)
        : await widget.page.session.queries.fetch(Queries.schedules);
    if (!mounted) return;
    check();
    // Never rebase a draft (including its revision) on a concurrent read.
    if (_protectDraft) {
      if (background) throw const RetryResource();
      return;
    }
    final updated = next.tasks.where((t) => t.id == id).firstOrNull;
    if (id != null && updated == null) {
      if (ModalRoute.of(context)!.isCurrent) {
        context.pop();
      } else if (background) {
        throw const RetryResource();
      }
      return;
    }
    final history = _RunHistory();
    if (!editing && id != null) {
      do {
        final page = history.offset != 0
            ? await api.scheduleHistory(id, history.offset)
            : background
            ? await widget.page.session.queries.fresh(_history(id))
            : await widget.page.session.queries.fetch(_history(id));
        if (!mounted) return;
        check();
        history.add(page);
      } while (history.more && history.offset < _runs.offset);
    }
    setState(() {
      if (editing && updated?.revision != task?.revision) _editor = GlobalKey<_EditorState>();
      index = next;
      if (!_changing) error = null;
      historyReady = true;
      _runs = history;
      _expanded.removeWhere((id) => !history.rows.containsKey(id));
    });
  }

  Future<void> _loadMore(String id, _RunHistory snapshot, int offset) => runRead(() async {
    if (selected != id || !identical(_runs, snapshot) || !_runs.more || _runs.offset != offset) return;
    _changing = false;
    appending = true;
    final page = await api.scheduleHistory(id, offset);
    if (!mounted || selected != id || !identical(_runs, snapshot) || _runs.offset != offset) return;
    _runs.add(page);
  });

  void edit({bool copy = false}) {
    final id = selected;
    context.go(id == null ? Routes.schedule('new') : '${Routes.schedule(id)}/${copy ? "duplicate" : "edit"}');
  }

  Future<void> _change(Future<void> Function() write) => runThenRead(() async {
    _changing = true;
    await write();
  }, load);

  Future<void> change(String op) => _change(() => api.changeSchedule(task!, op));

  @override
  Widget build(BuildContext context) {
    final t = task;
    final data = index;
    if (editing && (selected == null || t != null)) {
      return _Editor(
        key: _editor,
        session: widget.page.session,
        task: t,
        duplicate: widget.page.editor == ScheduleEditor.duplicate,
        leading: widget.page.leading,
        onClose: (id) {
          if (!ModalRoute.of(context)!.isCurrent) return;
          if (id == null || id == selected) {
            context.pop();
          } else {
            context.go(Routes.schedule(id));
          }
        },
      );
    }
    final policy = !widget.page.viewer && selected == null && !editing;
    final term = search.text.trim().toLowerCase();
    final create = CollectionCreate(context.l10n.scheduleNew, data == null || busy ? null : () => edit());
    final visible = widget.page.viewer
        ? data?.tasks
                  .where((x) => (filter == 'all' || x.state == filter) && x.name.toLowerCase().contains(term))
                  .toList() ??
              []
        : const <ScheduledTask>[];
    return SettingsPage(
      key: ValueKey(selected),
      tools: widget.page.viewer && selected == null
          ? BrowseTools(
              controller: search,
              placeholder: context.l10n.commonSearch,
              changed: (_) => setState(() {}),
              searching: searching,
              toggle: () => setState(() => searching = !searching),
              filter: BrowseTools.choices(
                label: context.l10n.schedulesTasks,
                items: {
                  for (final f in ['all', 'active', 'paused', 'completed', 'blocked']) f: _state(f),
                },
                value: filter,
                change: (f) {
                  if (f != null) setState(() => filter = f);
                },
              ),
            )
          : null,
      pattern: policy
          ? const Preferences()
          : selected == null
          ? Collection(create: create)
          : const Detail(),
      leading: widget.page.leading,
      heading: policy
          ? const SettingsHeading.category(SettingsCategory.scheduledTasks)
          : SettingsHeading.secondary(context.l10n.schedulesTitle),
      error: error,
      retry: retryRead,
      children: [
        if (policy && (data != null || busy)) ...[
          TRSettingsForm(
            children: [
              TRNavigationRow.toggle(
                label: Text(context.l10n.schedulesEnable),
                description: Text(context.l10n.schedulesExecutionHint),
                checked: data?.enabled ?? false,
                onChanged: data == null || busy
                    ? null
                    : (v) => _change(() => api.scheduleSettings(v, data.access)),
              ),
              if (data == null)
                TRNavigationRow.staticContent(
                  label: Text(context.l10n.schedulesAccess),
                  description: const LoadingRegion(child: LoadingLine(.4)),
                )
              else
                _select(
                  context,
                  context.l10n.schedulesAccess,
                  data.access,
                  {
                    'off': context.l10n.mcpOff,
                    'read': context.l10n.commonReadOnly,
                    'read_write': context.l10n.environmentsReadWrite,
                  },
                  (v) => _change(() => api.scheduleSettings(data.enabled, v)),
                  enabled: !busy,
                ),
            ],
          ),
        ] else if (widget.page.viewer && selected == null && (data != null || busy)) ...[
          if (filter != 'all') TRText(_state(filter)),
          if (data != null && !data.enabled) TRText(context.l10n.schedulesDisabled),
          ...settingsCollection<ScheduledTask>(
            items: data == null ? null : visible,
            error: error,
            skeleton: const LoadingRows(
              settings: true,
              leading: Icon(LucideIcons.calendarClock),
              descriptionLines: 2,
            ),
            empty: term.isEmpty && filter == 'all'
                ? create.empty(title: context.l10n.schedulesEmpty, description: create.label)
                : SettingsEmptyState.clearFilters(
                    context.l10n.schedulesEmpty,
                    description: term.isNotEmpty ? context.l10n.filesClear : _state('all'),
                    clear: term.isNotEmpty
                        ? () => setState(search.clear)
                        : () => setState(() => filter = 'all'),
                  ),
            content: (rows) => [
              TRSettingsGroup(
                children: [
                  for (final row in rows)
                    TRNavigationRow(
                      leading: Icon(row.unread > 0 ? LucideIcons.bell : LucideIcons.calendarClock),
                      label: Text(
                        '${row.name}${row.unread > 0 ? context.l10n.schedulesUnread((row.unread).toString()) : ''}',
                      ),
                      description: Text(
                        '${scheduleDescription(row.trigger)}\n${row.state == 'active' ? context.l10n.schedulesNext((_local(row.next)).toString()) : _state(row.state)}${row.last == null ? '' : ' · ${_state(row.last!)}'}',
                      ),
                      onPressed: () => context.go(Routes.schedule(row.id)),
                    ),
                ],
              ),
            ],
          ),
        ] else if (t != null) ...[
          Section(
            title: t.name,
            description: '${_state(t.state)} · ${scheduleDescription(t.trigger)}',
            child: TRSettingsForm(
              children: [
                TRFlowColumn.group(
                  mainAxisSize: MainAxisSize.max,
                  children: [
                    if (t.state == 'active')
                      Text(context.l10n.schedulesNextLocal((_local(t.next)).toString())),
                    Text(
                      t.action['prompt'] as String? ??
                          t.action['message'] as String? ??
                          context.l10n.schedulesCapsule((t.action['name']).toString()),
                    ),
                    Text(
                      context.l10n.scheduleScopeValue(
                        (t.definition['project_id'] == null
                                ? context.l10n.notesGlobal
                                : widget.page.session.projects
                                          ?.where((p) => p.id == t.definition['project_id'])
                                          .firstOrNull
                                          ?.name ??
                                      context.l10n.scheduleMissingProject)
                            .toString(),
                      ),
                    ),
                  ],
                ),
                TRActionGroup(
                  children: [
                    if (['running', 'queued'].contains(t.last))
                      TRButton(
                        onPressed: busy ? null : () => change('stop'),
                        child: Text(context.l10n.chatStop),
                      )
                    else ...[
                      TRButton(
                        intent: AppAction.commit,
                        onPressed: busy || data?.enabled != true ? null : () => change('run'),
                        child: Text(context.l10n.schedulesRun),
                      ),
                      if (t.state == 'active' || t.state == 'paused')
                        TRButton(
                          onPressed: busy ? null : () => change(t.state == 'active' ? 'pause' : 'resume'),
                          child: Text(
                            t.state == 'active' ? context.l10n.commonPause : context.l10n.commonResume,
                          ),
                        ),
                    ],
                  ],
                ),
              ],
            ),
          ),
          if (!['running', 'queued'].contains(t.last)) ...[
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  leading: const Icon(LucideIcons.pencil),
                  label: Text(context.l10n.commonEdit),
                  onPressed: busy ? null : () => edit(),
                ),
                TRNavigationRow(
                  leading: const Icon(LucideIcons.copy),
                  label: Text(context.l10n.commonDuplicate),
                  onPressed: busy ? null : () => edit(copy: true),
                ),
              ],
            ),
            SettingsDangerZone(
              busy: busy,
              actions: [
                (
                  label: context.l10n.commonDelete,
                  title: context.l10n.commonDeletePrompt(t.name),
                  description: context.l10n.scheduleDeleteHint,
                  confirmed: () => change('delete'),
                ),
              ],
            ),
          ],
          Section(
            title: context.l10n.schedulesHistory,
            child: TRSettingsForm(
              children: [
                if (t.unread > 0)
                  TRButton(
                    onPressed: busy ? null : () => change('read'),
                    child: Text(context.l10n.schedulesMarkRead((t.unread).toString())),
                  ),
                if (!historyReady && error == null)
                  for (final width in [.58, .38, .69])
                    TRDisclosureRow.placeholder(
                      label: LoadingRegion(child: LoadingLine(width)),
                      description: const LoadingLine(.32),
                    )
                else if (historyReady && _runs.rows.isEmpty)
                  Text(context.l10n.capsulesNoRuns),
                for (final r in _runs.rows.values)
                  TRDisclosureRow(
                    key: ValueKey(r.id),
                    open: _expanded.contains(r.id),
                    onOpenChange: (open) => setState(() {
                      if (open) {
                        _expanded.add(r.id);
                      } else {
                        _expanded.remove(r.id);
                      }
                    }),
                    label: Text(_local(r.at)),
                    description: Text('${_state(r.state)}${r.manual ? context.l10n.schedulesManual : ''}'),
                    content: TRFlowColumn.group(
                      mainAxisSize: MainAxisSize.max,
                      children: [
                        if (r.started != null && r.finished != null)
                          Text(context.l10n.schedulesDuration((r.finished! - r.started!).toString())),
                        if (r.result.isNotEmpty) TRText.selectable(r.result),
                        if (r.conversation != null)
                          TRButton(
                            onPressed: () => context.go(Routes.conversation(r.conversation!)),
                            child: Text(context.l10n.schedulesOpenChat),
                          ),
                      ],
                    ),
                  ),
                if (appending)
                  for (final width in [.66, .56])
                    TRDisclosureRow.placeholder(
                      label: LoadingRegion(child: LoadingLine(width)),
                      description: const LoadingLine(.32),
                    )
                else if (_runs.more)
                  TRButton(
                    onPressed: busy ? null : () => _loadMore(t.id, _runs, _runs.offset),
                    child: Text(context.l10n.commonLoadMore),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
