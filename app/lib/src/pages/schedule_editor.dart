part of 'schedules_page.dart';

class _Editor extends StatefulWidget {
  const _Editor({
    required this.session,
    required this.task,
    required this.duplicate,
    required this.leading,
    required this.onClose,
  });
  final AppSession session;
  final ScheduledTask? task;
  final bool duplicate;
  final Widget? leading;
  final ValueChanged<String?> onClose;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  late final api = widget.session.api;
  final fields = <String, TextEditingController>{};
  String getText(String key) => fields[key]!.text.trim();
  String frequency = 'once', type = 'agent', project = '', notify = 'always', app = '';
  Set<int> weekdays = {1, 2, 3, 4, 5};
  bool last = false, busy = false;
  String? error;
  List<int> upcoming = [];
  List<String> apps = [];
  List<Project> projects = [];
  bool get updating => widget.task != null && !widget.duplicate;
  @override
  void initState() {
    super.initState();
    final t = widget.task;
    final d = t?.definition;
    final r = t?.trigger;
    final a = t?.action;
    frequency = r?['frequency'] ?? 'once';
    type = a?['type'] ?? 'agent';
    app = a?['name'] ?? '';
    project = d?['project_id'] ?? '';
    notify = d?['notify'] ?? 'always';
    last = r?['last_day'] == true;
    if (frequency == 'weekly') weekdays = (r!['weekdays'] as List).cast<int>().toSet();
    final later = DateTime.now().add(const Duration(hours: 1)).toString();
    final initial = <String, Object?>{
      'Name': t == null ? '' : '${t.name}${widget.duplicate ? ' (copy)' : ''}',
      'Instructions': a?['prompt'],
      'Message': a?['message'],
      'Arguments': jsonEncode(a?['args'] ?? {}),
      'Model ID': a?['model'],
      'Start date': r?['date'] ?? later.substring(0, 10),
      'Time': r?['time'] ?? later.substring(11, 16),
      'Time zone': r?['timezone'] ?? 'UTC',
      'Minutes': r?['minutes'] ?? 60,
      'End date': r?['until'],
      'Occurrences': r?['count'],
      'Grace period': d?['grace_minutes'],
      'Timeout': d?['timeout_minutes'] ?? 15,
    };
    for (final entry in initial.entries) {
      fields[entry.key] = TextEditingController(text: entry.value?.toString() ?? '');
    }
    load();
  }

  Future<void> load() async {
    try {
      if (widget.task == null) {
        try {
          final zone = (await FlutterTimezone.getLocalTimezone()).identifier;
          if (mounted && getText('Time zone') == 'UTC') fields['Time zone']!.text = zone;
        } catch (_) {
          /* The editable UTC fallback is explicit. */
        }
      }
      projects = await api.projects();
      apps = await api.apps();
    } catch (e) {
      error = e.toString();
    }
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    for (final c in fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  int? number(String key) {
    final value = getText(key);
    if (value.isEmpty) return null;
    return int.tryParse(value) ?? (throw FormatException('$key must be a number'));
  }

  ScheduleJson trigger() => {
    'frequency': frequency,
    'timezone': getText('Time zone'),
    'date': getText('Start date'),
    'time': getText('Time'),
    if (frequency == 'interval') 'minutes': number('Minutes'),
    if (frequency == 'weekly') 'weekdays': weekdays.toList()..sort(),
    if (frequency == 'monthly') 'last_day': last,
    if (frequency != 'once') ...{
      if (getText('End date').isNotEmpty) 'until': getText('End date'),
      'count': number('Occurrences'),
    },
  };
  ScheduleJson definition() => {
    'name': getText('Name'),
    'project_id': project.isEmpty ? null : project,
    'notify': notify,
    'timeout_minutes': number('Timeout'),
    'grace_minutes': number('Grace period'),
    'trigger': trigger(),
    'action': switch (type) {
      'app' => {'type': type, 'name': app, 'args': jsonDecode(getText('Arguments'))},
      'reminder' => {'type': type, 'message': getText('Message')},
      _ => {
        'type': type,
        'prompt': getText('Instructions'),
        if (getText('Model ID').isNotEmpty) 'model': getText('Model ID'),
      },
    },
  };
  Future<void> submit(bool preview) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (preview) {
        final key = jsonEncode(trigger());
        final times = await api.previewSchedule(trigger());
        if (mounted && key == jsonEncode(trigger())) upcoming = times;
        return;
      }
      final d = definition();
      String id;
      if (updating) {
        id = widget.task!.id;
        await api.changeSchedule(widget.task!, 'edit', d);
      } else {
        id = await api.createSchedule(d);
      }
      if (mounted) widget.onClose(id);
    } catch (e) {
      error = e.toString();
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void update(VoidCallback f) => setState(() {
    f();
    upcoming = [];
    error = null;
  });
  Widget field(String key, [String? hint]) => TRTextField(
    label: key,
    controller: fields[key],
    placeholder: hint,
    onChanged: (_) {
      if (upcoming.isNotEmpty) update(() {});
    },
  );
  @override
  Widget build(BuildContext context) {
    final projectMap = {'': 'Global', for (final p in projects) p.id: p.name};
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(updating ? 'Edit task' : 'New task'),
        contentMaxWidth: pageMaxWidth,
        actions: [
          TRIconButton(
            label: 'Cancel editing',
            icon: const Icon(LucideIcons.x),
            onPressed: busy ? null : () => widget.onClose(null),
          ),
        ],
      ),
      children: [
        Section(
          title: 'Task',
          description: 'Each run starts fresh. Do not include passwords or tokens. Permissions are checked at run time.',
          child: _stack([
            field('Name'),
            _select('Action', type, {
              'agent': 'Agent task',
              'reminder': 'Reminder',
              if (project.isEmpty) 'app': 'App',
            }, (v) => update(() => type = v)),
            if (type == 'app') ...[
              if (apps.isEmpty)
                const Text('Install an app first.')
              else
                _select('Installed app', app, {
                  '': 'Choose an app',
                  if (app.isNotEmpty && !apps.contains(app)) app: 'Unavailable',
                  for (final name in apps) name: name,
                }, (v) => update(() => app = v)),
              field('Arguments', 'JSON object'),
              const Text(
                'Saving approves the current app version for scheduling. Changes to code or grants require review.',
              ),
            ] else ...[
              Text(type == 'agent' ? 'Instructions' : 'Message'),
              TRTextarea(
                controller: fields[type == 'agent' ? 'Instructions' : 'Message'],
                minLines: 3,
                placeholder: type == 'agent'
                    ? 'What should the assistant do?'
                    : 'What should we remind you about?',
              ),
              if (updating)
                Text('Scope: ${projectMap[project] ?? 'Unavailable project'}')
              else
                _select('Scope', project, {
                  ...projectMap,
                  if (!projectMap.containsKey(project)) project: 'Unavailable project',
                }, (v) => update(() => project = v)),
            ],
          ]),
        ),
        Section(
          title: 'Schedule',
          description:
              'Use a date in YYYY-MM-DD format and a 24-hour time. Intervals start at this date and time.',
          child: _stack([
            _select('Frequency', frequency, _frequencies, (v) => update(() => frequency = v)),
            if (frequency == 'interval') field('Minutes', 'At least 5'),
            if (frequency == 'weekly')
              _buttons([
                for (int i = 1; i <= 7; i++)
                  TRButton(
                    appearance: weekdays.contains(i) ? TRAppearance.solid : TRAppearance.outline,
                    intent: weekdays.contains(i) ? TRIntent.primary : TRIntent.neutral,
                    onPressed: () => update(() {
                      if (!weekdays.remove(i)) weekdays.add(i);
                    }),
                    child: Text(_week[i - 1]),
                  ),
              ]),
            if (frequency == 'monthly')
              Row(
                children: [
                  const Expanded(child: Text('Last day of each month')),
                  TRSwitch(
                    checked: last,
                    semanticLabel: 'Last day of each month',
                    onCheckedChange: (v) => update(() => last = v),
                  ),
                ],
              ),
            field('Start date', 'YYYY-MM-DD'),
            field('Time', 'HH:MM'),
            field('Time zone', 'Asia/Seoul'),
            if (frequency != 'once') ...[
              field('End date', 'Optional · YYYY-MM-DD'),
              field('Occurrences', 'Optional · includes missed runs'),
            ],
            TRButton(onPressed: busy ? null : () => submit(true), child: const Text('Preview schedule')),
            if (upcoming.isNotEmpty) Text('Upcoming runs (device time)\n${upcoming.map(_local).join('\n')}'),
          ]),
        ),
        Section(
          title: 'Results',
          description: 'Notifications appear in AGENT. No email or device push is sent.',
          child: _stack([
            _select('Notify', notify, {
              'always': 'Always',
              'failure': 'Only on failure',
              'never': 'Never',
            }, (v) => update(() => notify = v)),
            TRCollapsible(
              trigger: const Text('Advanced options'),
              content: _stack([
                if (type == 'agent') field('Model ID', 'Default model'),
                if (type != 'reminder') field('Timeout', 'Minutes · 1–60'),
                field('Grace period', 'Minutes · 0 to skip missed runs'),
                const Text(
                  'Only the latest missed run is considered. Defaults: one hour, one minute for apps, unlimited for one-time reminders.',
                ),
              ]),
            ),
          ]),
        ),
        if (error != null) ErrorAlert(error!),
        if (updating) const Text('Saving restarts the schedule and occurrence count.'),
        _buttons([
          TRButton(
            intent: TRIntent.primary,
            onPressed: busy ? null : () => submit(false),
            child: Text(updating ? 'Save task' : 'Create task'),
          ),
          TRButton(onPressed: busy ? null : () => widget.onClose(null), child: const Text('Cancel')),
        ]),
      ],
    );
  }
}
