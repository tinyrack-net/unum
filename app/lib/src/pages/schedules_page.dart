import '../queries.dart';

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
import '../editor.dart' show confirmDiscard;
import '../router.dart';
import '../session.dart';
import '../loading.dart';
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

Widget _stack(List<Widget> children) =>
    Column(crossAxisAlignment: CrossAxisAlignment.stretch, spacing: TRSpacing.medium, children: children);
Widget _buttons(List<Widget> children) =>
    Wrap(spacing: TRSpacing.small, runSpacing: TRSpacing.small, children: children);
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

class SchedulesPage extends StatefulWidget {
  const SchedulesPage({required this.session, this.leading, this.id, this.editor, super.key});
  final String? id;
  final ScheduleEditor? editor;
  final AppSession session;
  final Widget? leading;
  @override
  State<SchedulesPage> createState() => _SchedulesState();
}

class _SchedulesState extends State<SchedulesPage> with ReloadOnReturn {
  @override
  void reload() {
    if (!editing) run(load);
  }

  String? get selected => widget.id;
  bool get editing => widget.editor != null;
  late final api = widget.session.api;
  ScheduleIndex? index;
  String? error;
  String filter = 'all';
  List<ScheduleRun> runs = [];
  bool busy = false, more = false;
  ScheduledTask? get task => index?.tasks.where((t) => t.id == selected).firstOrNull;
  Timer? timer;
  bool historyReady = false, appending = false;
  @override
  void initState() {
    super.initState();
    if (widget.editor == ScheduleEditor.create) return;
    index = widget.session.queries.peek(Queries.schedules);

    run(load);
    if (editing) return;
    timer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (ModalRoute.of(context)?.isCurrent == true && !busy && error == null) run(load, silent: true);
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
      appending = false;
      if (mounted) setState(() {});
    }
  }

  Future<void> load() async {
    final id = selected;
    final next = await widget.session.queries.fetch(Queries.schedules);
    if (!mounted) return;
    index = next;
    if (id == null) return;
    if (task == null) {
      if (ModalRoute.of(context)!.isCurrent) context.pop();
      return;
    }
    if (editing) return;
    if (runs.length > 30) return;
    final page = await api.scheduleHistory(id, 0);
    if (selected == id) {
      historyReady = true;
      runs = page;
      more = page.length == 30;
    }
  }

  void edit({bool copy = false}) {
    final id = selected;
    context.go(id == null ? Routes.schedule('new') : '${Routes.schedule(id)}/${copy ? "duplicate" : "edit"}');
  }

  Future<void> change(String op) async {
    final t = task!;
    if (op == 'delete') {
      final ok = await showTRAlertDialog<bool>(
        context: context,
        builder: (c) => TRAlertDialog(
          title: Text(context.l10n.commonDeletePrompt((t.name).toString())),
          description: Text(context.l10n.scheduleDeleteHint),
          actions: [
            TRButton(onPressed: () => Navigator.pop(c), child: Text(context.l10n.commonCancel)),
            TRButton(
              intent: TRIntent.danger,
              onPressed: () => Navigator.pop(c, true),
              child: Text(context.l10n.commonDelete),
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
    if (editing && (selected == null || t != null)) {
      return _Editor(
        session: widget.session,
        task: t,
        duplicate: widget.editor == ScheduleEditor.duplicate,
        leading: widget.leading,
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
    final visible = data?.tasks.where((x) => filter == 'all' || x.state == filter).toList() ?? [];
    return PageBody(
      key: ValueKey(selected),
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.schedulesTitle),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          if (selected == null)
            TRPaneAction(
              label: context.l10n.scheduleNew,
              icon: LucideIcons.plus,
              intent: TRIntent.primary,
              onPressed: data == null ? null : () => edit(),
            ),
          TRPaneAction(
            iconOnly: true,
            label: context.l10n.schedulesRefresh,
            icon: LucideIcons.refreshCw,
            onPressed: busy ? null : () => run(load),
          ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (selected == null && (data != null || busy)) ...[
          TRSettingsForm(
            children: [
              TRNavigationRow.toggle(
                label: Text(context.l10n.schedulesEnable),
                description: Text(context.l10n.schedulesExecutionHint),
                checked: data?.enabled ?? false,
                onChanged: data == null || busy
                    ? null
                    : (v) => run(() async {
                        await api.scheduleSettings(v, data.access);
                        await load();
                      }),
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
                  (v) => run(() async {
                    await api.scheduleSettings(data.enabled, v);
                    await load();
                  }),
                  enabled: !busy,
                ),
            ],
          ),

          TRSettingsForm(
            children: [
              TRSelect<String>.controlled(
                label: context.l10n.schedulesTasks,
                presentation: TRSelectPresentation.adaptive(context),
                value: filter,
                items: [
                  for (final f in ['all', 'active', 'paused', 'completed', 'blocked'])
                    TRSelectItem(value: f, label: _state(f)),
                ],
                onValueChange: (f) {
                  if (f != null) setState(() => filter = f);
                },
              ),
            ],
          ),
          TRText(context.l10n.schedulesHint, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
          if (data == null)
            const LoadingRegion(
              child: TRSettingsGroup(
                children: [
                  TRNavigationRow.staticContent(
                    leading: Icon(LucideIcons.calendarClock),
                    label: LoadingLine(.5),
                    description: LoadingLine(.7),
                  ),
                ],
              ),
            )
          else ...[
            if (!data.enabled) TRText(context.l10n.schedulesDisabled),
            if (visible.isEmpty)
              TRSettingsGroup(
                children: [
                  TRNavigationRow(
                    label: Text(context.l10n.schedulesEmpty),
                    description: Text(filter == "all" ? context.l10n.scheduleNew : _state("all")),
                    onPressed: busy ? null : () => filter == "all" ? edit() : setState(() => filter = "all"),
                  ),
                ],
              )
            else
              TRSettingsGroup(
                children: [
                  for (final row in visible)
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
        ] else if (t != null) ...[
          Section(
            title: t.name,
            description: '${_state(t.state)} · ${scheduleDescription(t.trigger)}',
            child: TRSettingsForm(
              children: [
                _stack([
                  if (t.state == 'active') Text(context.l10n.schedulesNextLocal((_local(t.next)).toString())),
                  Text(
                    t.action['prompt'] as String? ??
                        t.action['message'] as String? ??
                        context.l10n.schedulesCapsule((t.action['name']).toString()),
                  ),
                  Text(
                    context.l10n.scheduleScopeValue(
                      (t.definition['project_id'] == null
                              ? context.l10n.notesGlobal
                              : widget.session.projects
                                        ?.where((p) => p.id == t.definition['project_id'])
                                        .firstOrNull
                                        ?.name ??
                                    context.l10n.scheduleMissingProject)
                          .toString(),
                    ),
                  ),
                ]),
                _buttons([
                  if (['running', 'queued'].contains(t.last))
                    TRButton(
                      onPressed: busy ? null : () => run(() => change('stop')),
                      child: Text(context.l10n.chatStop),
                    )
                  else ...[
                    TRButton(
                      intent: TRIntent.primary,
                      onPressed: busy || data?.enabled != true ? null : () => run(() => change('run')),
                      child: Text(context.l10n.schedulesRun),
                    ),
                    if (t.state == 'active' || t.state == 'paused')
                      TRButton(
                        onPressed: busy
                            ? null
                            : () => run(() => change(t.state == 'active' ? 'pause' : 'resume')),
                        child: Text(
                          t.state == 'active' ? context.l10n.commonPause : context.l10n.commonResume,
                        ),
                      ),
                  ],
                ]),
              ],
            ),
          ),
          if (!['running', 'queued'].contains(t.last))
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
                TRNavigationRow(
                  leading: const Icon(LucideIcons.trash2),
                  label: TRText(context.l10n.commonDelete, color: TRTextColor.danger),
                  disclosure: false,
                  onPressed: busy ? null : () => run(() => change('delete')),
                ),
              ],
            ),
          Section(
            title: context.l10n.schedulesHistory,
            child: TRSettingsForm(
              children: [
                if (t.unread > 0)
                  TRButton(
                    onPressed: busy ? null : () => run(() => change('read')),
                    child: Text(context.l10n.schedulesMarkRead((t.unread).toString())),
                  ),
                if (!historyReady && error == null)
                  const LoadingRegion(child: LoadingRows(leading: Icon(LucideIcons.chevronRight)))
                else if (historyReady && runs.isEmpty)
                  Text(context.l10n.capsulesNoRuns),
                for (final r in runs)
                  TRCollapsible(
                    embedded: true,
                    trigger: Text(
                      '${_local(r.at)} · ${_state(r.state)}${r.manual ? context.l10n.schedulesManual : ''}',
                    ),
                    content: _stack([
                      if (r.started != null && r.finished != null)
                        Text(context.l10n.schedulesDuration((r.finished! - r.started!).toString())),
                      if (r.result.isNotEmpty) TRText.selectable(r.result),
                      if (r.conversation != null)
                        TRButton(
                          onPressed: () => context.go(Routes.conversation(r.conversation!)),
                          child: Text(context.l10n.schedulesOpenChat),
                        ),
                    ]),
                  ),
                if (appending)
                  const LoadingRegion(
                    child: LoadingRows(leading: Icon(LucideIcons.chevronRight), widths: [.66, .56]),
                  )
                else if (more)
                  TRButton(
                    onPressed: busy
                        ? null
                        : () => run(() async {
                            appending = true;
                            final page = await api.scheduleHistory(t.id, runs.length);
                            if (selected == t.id) {
                              runs.addAll(page);
                              more = page.length == 30;
                            }
                          }),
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
