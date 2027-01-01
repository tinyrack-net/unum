import '../product_layout.dart' show AppGap;
import '../command_lane.dart';
import '../action_roles.dart';
import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';
import 'settings_page.dart' show SettingsCategory;

import 'package:intl/intl.dart';
import 'package:unum_app/src/l10n/localization.dart';

import 'dart:async';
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
  bool inlineValue = false,
}) => TRSelect<String>.controlled(
  inlineValue: inlineValue,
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

const _pageSize = 30;

class _RunHistory {
  final rows = <ScheduleRun>[];
  final ids = <String>{};
  int pages = 0;
  int? before;
  void add(List<ScheduleRun> page) {
    final visible = page.take(_pageSize);
    for (final run in visible) {
      if (ids.add(run.id)) rows.add(run);
    }
    pages++;
    before = page.length > _pageSize ? visible.last.sequence : null;
  }
}

// Mount only small groups of divided rows, even after many pages. Expansion
// state lives outside the sliver so a recycled group can restore it by id.
Widget _scheduleRows({
  required Key key,
  required List<Widget> header,
  String? title,
  required int count,
  required Widget Function(int start, int end) group,
}) {
  const size = 5;
  return SliverMainAxisGroup(
    key: key,
    slivers: [
      if (header.isNotEmpty || title != null)
        SliverToBoxAdapter(
          child: TRFlowColumn.pageGroups(
            children: [
              ...header,
              if (title != null) TRSettingsSection.heading(title: title),
            ],
          ),
        ),
      SliverList.builder(
        itemCount: (count + size - 1) ~/ size,
        itemBuilder: (context, i) => Padding(
          padding: i == 0 && (header.isEmpty || title != null)
              ? EdgeInsets.zero
              : EdgeInsets.only(top: AppGap.of(context).pageGroup),
          child: group(i * size, ((i + 1) * size).clamp(0, count)),
        ),
      ),
    ],
  );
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
    _debounce?.cancel();
    search.dispose();
    super.dispose();
  }

  Timer? _debounce;
  String term = '';
  bool _pending = false;
  int _jobPages = 1;
  String? get _stateFilter => filter == 'all' ? null : filter;
  Query<ScheduleIndex> get _jobs {
    final id = selected;
    final q = term;
    final state = _stateFilter;
    if (id == null && q.isEmpty && state == null) return Queries.schedules;
    return actionSession.queries.scheduleSelection(id, q, state);
  }

  void _refilter({String? state}) {
    final q = search.text.trim().toLowerCase();
    if ((state ?? filter) == filter && q == term) return;
    _debounce?.cancel();
    setState(() {
      _revision++;
      term = q;
      filter = state ?? filter;
      index = null;
      _jobPages = 1;
      error = null;
      _pending = true;
    });
    if (state == null && q.isNotEmpty) {
      _debounce = Timer(const Duration(milliseconds: 200), _applyFilter);
    } else {
      _applyFilter();
    }
  }

  void _applyFilter() {
    if (mounted && _pending && !busy && _debounce?.isActive != true) {
      _pending = false;
      _reloadRead();
    }
  }

  final _expanded = <String>{};
  _RunHistory _runs = _RunHistory();
  Query<List<ScheduleRun>> _history(String id) =>
      actionSession.queries.key(('schedules', id), (api) => api.scheduleHistory(id, limit: _pageSize + 1));
  var _editor = GlobalKey<_EditorState>();
  bool get _protectDraft => _editor.currentState?.dirty == true || _editor.currentState?.saving == true;
  ScheduledTask? get task =>
      selected == null ? null : index?.tasks.where((t) => t.id == selected).firstOrNull;
  int _revision = 0;
  bool _changing = false;
  bool historyReady = false, appending = false;
  @override
  void initState() {
    super.initState();
    if (widget.page.editor == ScheduleEditor.create) return;
    final queries = widget.page.session.queries;
    index = queries.peek(_jobs);
    if (!editing && selected != null) {
      final cached = queries.peek(_history(selected!));
      if (cached != null) {
        historyReady = true;
        _runs.add(cached);
      }
    }
    _reloadRead();
    watchResources(widget.page.session, {'schedules'}, () async {
      if (busy || _pending) throw const RetryResource();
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
    if (_pending) {
      error = null;
      scheduleMicrotask(_applyFilter);
    }
  }

  Future<void> load({bool background = false}) async {
    if (!mounted) return;
    final id = selected;
    final revision = _revision;
    void check() {
      if (background && (busy || revision != _revision || id != selected)) throw const RetryResource();
    }

    if (!background) _changing = false;
    var next = background
        ? await actionSession.queries.fresh(_jobs)
        : await actionSession.queries.fetch(_jobs);
    if (!mounted || _pending) return;
    check();
    var pages = 1;
    if (_jobPages > 1 && next.nextCursor != null) {
      final tasks = {for (final task in next.tasks) task.id: task};
      while (pages < _jobPages && next.nextCursor != null) {
        next = await _jobPage(next.nextCursor!);
        if (!mounted || _pending) return;
        check();
        for (final task in next.tasks) {
          tasks[task.id] = task;
        }
        pages++;
      }
      next = ScheduleIndex(next.enabled, next.access, tasks.values.toList(), next.nextCursor);
    }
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
    if (updated != null && actionSession.hasMoreProjects) {
      await actionSession.ensureProject(updated.definition['project_id'] as String?);
      if (!mounted) return;
      check();
    }
    final history = _RunHistory();
    if (!editing && id != null) {
      do {
        final page = history.before != null
            ? await api.scheduleHistory(id, before: history.before, limit: _pageSize + 1)
            : background
            ? await widget.page.session.queries.fresh(_history(id))
            : await widget.page.session.queries.fetch(_history(id));
        if (!mounted) return;
        check();
        history.add(page);
      } while (history.before != null && history.pages < _runs.pages);
    }
    setState(() {
      if (editing && updated?.revision != task?.revision) _editor = GlobalKey<_EditorState>();
      index = next;
      _jobPages = pages;
      if (!_changing) error = null;
      historyReady = true;
      _runs = history;
      _expanded.removeWhere((id) => !history.ids.contains(id));
    });
  }

  Future<ScheduleIndex> _jobPage(String cursor) => actionSession.queries.readJobs(term, _stateFilter, cursor);

  Future<void> _moreJobs(ScheduleIndex snapshot) => runRead(() async {
    if (index != snapshot || snapshot.nextCursor == null) return;
    appending = true;
    final page = await _jobPage(snapshot.nextCursor!);
    if (!mounted || index != snapshot) return;
    final tasks = {
      for (final task in [...snapshot.tasks, ...page.tasks]) task.id: task,
    };
    index = ScheduleIndex(page.enabled, page.access, tasks.values.toList(), page.nextCursor);
    _jobPages++;
  });

  Future<void> _loadMore(String id, _RunHistory snapshot, int before) => runRead(() async {
    if (selected != id || _runs != snapshot || _runs.before != before) return;
    _changing = false;
    appending = true;
    final page = await api.scheduleHistory(id, before: before, limit: _pageSize + 1);
    if (!mounted || selected != id || _runs != snapshot || _runs.before != before) return;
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
    final l = context.l10n;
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
    final create = CollectionCreate(context.l10n.scheduleNew, data == null || busy ? null : () => edit());
    final viewing = widget.page.viewer && selected == null;
    final jobs = viewing ? data?.tasks : null;
    final rows = _runs.rows;
    final before = _runs.before;
    final snapshot = _runs;
    final VoidCallback? more = busy || retryRead != null
        ? null
        : viewing && data != null && data.nextCursor != null
        ? () => _moreJobs(data)
        : t != null && before != null
        ? () => _loadMore(t.id, snapshot, before)
        : null;
    final jobTitle = filter == 'all' ? null : _state(filter);
    final jobHeader = [if (data != null && !data.enabled) TRText(context.l10n.schedulesDisabled)];
    final showWriteError = _changing && error != null && retryRead == null && t != null;
    final details = <Widget>[
      if (showWriteError) SettingsErrorState(error!),
      if (t != null) ...[
        Section(
          title: t.name,
          description: '${_state(t.state)} · ${scheduleDescription(t.trigger)}',
          child: TRSettingsForm(
            children: [
              if (t.state == 'active')
                TRNavigationRow.staticContent(label: Text(l.schedulesNextLocal(_local(t.next)))),
              TRNavigationRow.staticContent(
                label: Text(l.scheduleScope),
                description: Text(
                  t.definition['project_id'] == null
                      ? l.notesGlobal
                      : widget.page.session.projects
                                ?.where((p) => p.id == t.definition['project_id'])
                                .firstOrNull
                                ?.name ??
                            l.scheduleMissingProject,
                ),
              ),
              if (t.action['prompt'] case final String prompt)
                TRNavigationRow.staticContent(
                  label: Text(l.skillsInstructions),
                  description: AppText.selectableDetail(prompt),
                )
              else if (t.action['message'] case final String message)
                TRNavigationRow.staticContent(
                  label: Text(l.scheduleMessage),
                  description: AppText.selectableDetail(message),
                )
              else ...[
                TRNavigationRow.staticContent(
                  label: Text(l.commonCapsule),
                  description: Text('${t.action['name']}'),
                ),
                if (t.action['tool'] case final String tool)
                  TRNavigationRow.staticContent(label: Text(l.capsuleTool), description: Text(tool)),
              ],
            ],
          ),
        ),
        TRSettingsGroup(
          children: [
            if (['running', 'queued'].contains(t.last))
              TRNavigationRow(
                disclosure: false,
                label: Text(l.chatStop),
                onPressed: busy ? null : () => change('stop'),
              )
            else ...[
              TRNavigationRow(
                disclosure: false,
                label: Text(l.schedulesRun),
                onPressed: busy || data?.enabled != true ? null : () => change('run'),
              ),
              if (t.state == 'active' || t.state == 'paused')
                TRNavigationRow(
                  disclosure: false,
                  label: Text(t.state == 'active' ? l.commonPause : l.commonResume),
                  onPressed: busy ? null : () => change(t.state == 'active' ? 'pause' : 'resume'),
                ),
            ],
          ],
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
        if (rows.isEmpty && (historyReady || error == null))
          Section.list(
            title: l.schedulesHistory,
            children: [
              if (t.unread > 0)
                TRNavigationRow(
                  disclosure: false,
                  onPressed: busy ? null : () => change('read'),
                  label: Text(context.l10n.schedulesMarkRead(t.unread.toString())),
                ),
              if (!historyReady)
                for (final width in [.58, .38, .69])
                  TRDisclosureRow.placeholder(
                    label: LoadingRegion(child: LoadingLine(width)),
                    description: const LoadingLine(.32),
                  )
              else
                Text(context.l10n.capsulesNoRuns),
            ],
          ),
      ],
    ];
    return SettingsPage(
      key: ValueKey(selected),
      next: more,
      collection: jobs != null && jobs.isNotEmpty
          ? _scheduleRows(
              key: ValueKey((term, filter)),
              header: jobHeader,
              title: jobTitle,
              count: jobs.length,
              group: (start, end) => TRSettingsGroup(
                children: [
                  for (final row in jobs.getRange(start, end))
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
            )
          : t != null && rows.isNotEmpty
          ? _scheduleRows(
              key: ValueKey(t.id),
              header: details,
              title: l.schedulesHistory,
              count: rows.length,
              group: (start, end) => TRSettingsForm(
                children: [
                  if (start == 0 && t.unread > 0)
                    TRNavigationRow(
                      disclosure: false,
                      onPressed: busy ? null : () => change('read'),
                      label: Text(context.l10n.schedulesMarkRead(t.unread.toString())),
                    ),
                  for (final r in rows.getRange(start, end))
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
                            TRDividedRows(
                              children: [
                                TRNavigationRow(
                                  onPressed: () => context.go(Routes.conversation(r.conversation!)),
                                  label: Text(context.l10n.schedulesOpenChat),
                                ),
                              ],
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            )
          : null,
      tools: widget.page.viewer && selected == null
          ? BrowseTools(
              controller: search,
              placeholder: context.l10n.commonSearch,
              changed: (_) => _refilter(),
              searching: searching,
              toggle: () => setState(() => searching = !searching),
              filter: BrowseTools.choices(
                label: context.l10n.schedulesTasks,
                items: {
                  for (final f in ['all', 'active', 'paused', 'completed', 'blocked']) f: _state(f),
                },
                value: filter,
                change: (f) {
                  if (f != null) _refilter(state: f);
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
      error: showWriteError ? null : error,
      retry: retryRead,
      children: [
        if (policy && (data != null || busy)) ...[
          TRSettingsForm(
            key: SettingsTarget.anchor(context, 'tasks'),
            children: [
              TRNavigationRow.toggle(
                label: Text(l.schedulesEnable),
                description: data?.enabled == false ? Text(l.schedulesPausedHint) : null,
                checked: data?.enabled ?? false,
                onChanged: data == null || busy
                    ? null
                    : (v) => _change(() => api.scheduleSettings(v, data.access)),
              ),
              accessChoice(
                context,
                label: l.schedulesAccess,
                access: data?.access,
                enabled: data != null && !busy,
                descriptions: (
                  off: l.scheduleOffChoice,
                  read: l.scheduleReadChoice,
                  write: l.scheduleWriteChoice,
                ),
                onChanged: (v) {
                  if (data != null) _change(() => api.scheduleSettings(data.enabled, v));
                },
              ),
            ],
          ),
        ] else if (viewing) ...[
          if (jobs == null || jobs.isEmpty) ...jobHeader,
          ...settingsCollection<ScheduledTask>(
            section: jobTitle == null ? null : (child) => TRSettingsSection(title: jobTitle, child: child),
            items: jobs,
            error: showWriteError ? null : error,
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
                        ? () {
                            search.clear();
                            _refilter();
                          }
                        : () => _refilter(state: 'all'),
                  ),
            content: (_) => const [], // Loaded rows live in the lazy sliver.
          ),
        ] else if (rows.isEmpty)
          ...details,
        if (more != null || appending)
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                disclosure: false,
                onPressed: more,
                trailing: appending ? const TRSpinner(uiSize: TRVisualSize.sm) : null,
                label: Text(l.commonLoadMore),
              ),
            ],
          ),
      ],
    );
  }
}
