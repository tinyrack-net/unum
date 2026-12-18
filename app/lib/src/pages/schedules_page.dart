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
import '../widgets.dart';

part 'schedule_editor.dart';

const _week = ['Mon', 'Tue', 'Wed', 'Thu', 'Fri', 'Sat', 'Sun'];
const _frequencies = {
  'once': 'Once',
  'interval': 'At intervals',
  'daily': 'Daily',
  'weekly': 'Weekly',
  'monthly': 'Monthly',
};
String _local(int t) => DateTime.fromMillisecondsSinceEpoch(t * 1000).toString().substring(0, 16);
String _state(String s) => s[0].toUpperCase() + s.substring(1).replaceAll('_', ' ');
String scheduleDescription(ScheduleJson t) {
  final when = switch (t['frequency']) {
    'once' => t['date'],
    'interval' => 'Every ${t['minutes']} min from ${t['date']}',
    'weekly' => (t['weekdays'] as List).cast<int>().map((n) => _week[n - 1]).join(', '),
    'monthly' =>
      t['last_day'] == true
          ? 'Last day of each month'
          : 'Monthly on day ${t['date'].toString().split('-').last}',
    _ => 'Daily',
  };
  return '$when · ${t['time']} ${t['timezone']}';
}

Widget _stack(List<Widget> children) =>
    Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: TRSpacing.medium, children: children);
Widget _buttons(List<Widget> children) =>
    Wrap(spacing: TRSpacing.small, runSpacing: TRSpacing.small, children: children);
Widget _select(String label, String value, Map<String, String> choices, ValueChanged<String> change) =>
    _stack([
      Text(label),
      TRSelect<String>.controlled(
        value: value,
        items: [for (final entry in choices.entries) TRSelectItem(value: entry.key, label: entry.value)],
        onValueChange: (v) {
          if (v != null) change(v);
        },
      ),
    ]);

class SchedulesPage extends StatefulWidget {
  const SchedulesPage({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<SchedulesPage> createState() => _SchedulesState();
}

class _SchedulesState extends State<SchedulesPage> {
  late final api = widget.session.api;
  ScheduleIndex? index;
  String? selected, error;
  String filter = 'all';
  List<ScheduleRun> runs = [];
  bool busy = false, more = false, editing = false, duplicate = false;
  ScheduledTask? get task => index?.tasks.where((t) => t.id == selected).firstOrNull;
  Timer? timer;
  @override
  void initState() {
    super.initState();
    run(load);
    timer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (!editing && !busy && error == null) run(load, silent: true);
    });
  }

  @override
  void dispose() {
    timer?.cancel();
    super.dispose();
  }

  Future<void> run(Future<void> Function() f, {bool silent = false}) async {
    if (busy) return;
    busy = true;
    if (!silent) setState(() => error = null);
    try {
      await f();
    } catch (e) {
      if (e is ApiException && e.status == 401) {
        await widget.session.unauthorized();
      } else {
        error = e.toString();
      }
    } finally {
      busy = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> load() async {
    final id = selected;
    final next = await api.schedules();
    if (!mounted || editing || id != selected) return;
    index = next;
    if (task == null) {
      selected = null;
      runs = [];
      return;
    }
    if (runs.length > 30) return;
    final page = await api.scheduleHistory(id!, 0);
    if (selected == id) {
      runs = page;
      more = page.length == 30;
    }
  }

  void open(String? id) {
    setState(() {
      selected = id;
      runs = [];
      error = null;
      more = false;
    });
    if (!busy) run(load);
  }

  void edit({bool copy = false}) {
    setState(() {
      error = null;
      duplicate = copy;
      editing = true;
    });
  }

  Future<void> change(String op) async {
    final t = task!;
    if (op == 'delete') {
      final ok = await showTRAlertDialog<bool>(
        context: context,
        builder: (c) => TRAlertDialog(
          title: Text('Delete ${t.name}?'),
          description: const Text(
            'This removes the task and its run history. Conversations you continued are kept.',
          ),
          actions: [
            TRButton(onPressed: () => Navigator.pop(c), child: const Text('Cancel')),
            TRButton(
              intent: TRIntent.danger,
              onPressed: () => Navigator.pop(c, true),
              child: const Text('Delete'),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    await api.changeSchedule(t, op);
    runs = [];
    await load();
  }

  @override
  Widget build(BuildContext context) {
    final t = task;
    final data = index;
    if (editing) {
      return _Editor(
        session: widget.session,
        task: t,
        duplicate: duplicate,
        leading: widget.leading,
        onClose: (id) {
          setState(() {
            editing = false;
          });
          open(id ?? selected);
        },
      );
    }
    final visible = data?.tasks.where((x) => filter == 'all' || x.state == filter).toList() ?? [];
    return PageBody(
      key: ValueKey(selected),
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Scheduled tasks'),
        contentMaxWidth: pageMaxWidth,
        actions: [
          TRIconButton(
            label: 'Refresh tasks',
            icon: const Icon(LucideIcons.refreshCw),
            onPressed: busy ? null : () => run(load),
          ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (data == null && busy) const Center(child: TRSpinner()),
        if (data != null && t == null) ...[
          Section(
            title: 'Tasks',
            description: 'Run work on the server even when this device is offline. Times below are local to this device unless a time zone is shown.',
            child: _stack([
              _buttons([
                TRButton(
                  intent: TRIntent.primary,
                  leading: const Icon(LucideIcons.plus),
                  onPressed: () => edit(),
                  child: const Text('New task'),
                ),
                TRSelect<String>.controlled(
                  value: filter,
                  items: [
                    for (final f in ['all', 'active', 'paused', 'completed', 'blocked'])
                      TRSelectItem(value: f, label: _state(f)),
                  ],
                  onValueChange: (f) {
                    if (f != null) setState(() => filter = f);
                  },
                ),
              ]),
              if (!data.enabled) const TRText('Scheduled execution is disabled.'),
              if (visible.isEmpty) const TRText('No tasks to show.', color: TRTextColor.muted),
              for (final row in visible)
                TRNavigationRow(
                  leading: Icon(row.unread > 0 ? LucideIcons.bell : LucideIcons.calendarClock),
                  label: Text('${row.name}${row.unread > 0 ? ' · ${row.unread} new' : ''}'),
                  description: Text(
                    '${scheduleDescription(row.trigger)}\n${row.state == 'active' ? 'Next: ${_local(row.next)}' : _state(row.state)}${row.last == null ? '' : ' · ${_state(row.last!)}'}',
                  ),
                  onPressed: () => open(row.id),
                ),
            ]),
          ),
          Section(
            title: 'Execution and access',
            description: 'Disabling execution stops new runs, not work already running. Chat access is separate. Changes from chat always need confirmation.',
            child: _stack([
              Row(
                children: [
                  const Expanded(child: Text('Run scheduled tasks')),
                  TRSwitch(
                    checked: data.enabled,
                    semanticLabel: 'Run scheduled tasks',
                    onCheckedChange: (v) => run(() async {
                      await api.scheduleSettings(v, data.access);
                      await load();
                    }),
                  ),
                ],
              ),
              _select(
                'Assistant access',
                data.access,
                {'off': 'Off', 'read': 'Read only', 'read_write': 'Read & write'},
                (v) => run(() async {
                  await api.scheduleSettings(data.enabled, v);
                  await load();
                }),
              ),
            ]),
          ),
        ] else if (t != null) ...[
          _buttons([
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => open(null),
              child: const Text('All tasks'),
            ),
          ]),
          Section(
            title: t.name,
            description: '${_state(t.state)} · ${scheduleDescription(t.trigger)}',
            child: _stack([
              if (t.state == 'active') Text('Next run: ${_local(t.next)} (local)'),
              Text(
                t.action['prompt'] as String? ?? t.action['message'] as String? ?? 'App: ${t.action['name']}',
              ),
              Text(
                'Scope: ${t.definition['project_id'] == null ? 'Global' : widget.session.projects?.where((p) => p.id == t.definition['project_id']).firstOrNull?.name ?? 'Unavailable project'}',
              ),
              _buttons([
                if (['running', 'queued'].contains(t.last))
                  TRButton(
                    onPressed: busy ? null : () => run(() => change('stop')),
                    child: const Text('Stop'),
                  )
                else ...[
                  TRButton(
                    intent: TRIntent.primary,
                    onPressed: busy || data?.enabled != true ? null : () => run(() => change('run')),
                    child: const Text('Run now'),
                  ),
                  if (t.state == 'active' || t.state == 'paused')
                    TRButton(
                      onPressed: busy
                          ? null
                          : () => run(() => change(t.state == 'active' ? 'pause' : 'resume')),
                      child: Text(t.state == 'active' ? 'Pause' : 'Resume'),
                    ),
                  TRButton(onPressed: busy ? null : () => edit(), child: const Text('Edit')),
                  TRButton(onPressed: busy ? null : () => edit(copy: true), child: const Text('Duplicate')),
                  TRButton(
                    intent: TRIntent.danger,
                    appearance: TRAppearance.ghost,
                    onPressed: busy ? null : () => run(() => change('delete')),
                    child: const Text('Delete'),
                  ),
                ],
              ]),
            ]),
          ),
          Section(
            title: 'Run history',
            child: _stack([
              if (t.unread > 0)
                TRButton(
                  onPressed: busy ? null : () => run(() => change('read')),
                  child: Text('Mark ${t.unread} as read'),
                ),
              if (runs.isEmpty) const Text('No runs yet.'),
              for (final r in runs)
                TRCollapsible(
                  trigger: Text('${_local(r.at)} · ${_state(r.state)}${r.manual ? ' · Manual' : ''}'),
                  content: _stack([
                    if (r.started != null && r.finished != null)
                      Text('Duration: ${r.finished! - r.started!}s'),
                    if (r.result.isNotEmpty) SelectableText(r.result),
                    if (r.conversation != null)
                      TRButton(
                        onPressed: () => context.go(Routes.conversation(r.conversation!)),
                        child: const Text('Open conversation'),
                      ),
                  ]),
                ),
              if (more)
                TRButton(
                  onPressed: busy
                      ? null
                      : () => run(() async {
                          final page = await api.scheduleHistory(t.id, runs.length);
                          if (selected == t.id) {
                            runs.addAll(page);
                            more = page.length == 30;
                          }
                        }),
                  child: const Text('Load more'),
                ),
            ]),
          ),
        ],
      ],
    );
  }
}
