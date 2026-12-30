part of 'schedules_page.dart';

class _Editor extends StatefulWidget {
  const _Editor({
    super.key,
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

class _EditorState extends State<_Editor>
    with CommandLane, SettingsAsyncAction, SettingsEditorController, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  late final api = widget.session.api;
  final fields = <String, TextEditingController>{};
  String getText(String key) => fields[key]!.text.trim();
  String frequency = 'once', type = 'agent', project = '', notify = 'always', capsule = '';
  Set<int> weekdays = {1, 2, 3, 4, 5};
  bool last = false, zoneEdited = false;
  late bool _limitsOpen;
  int _draftRevision = 0;
  List<int> upcoming = [];
  List<String> capsules = [], tools = [];
  String tool = '';
  Query<List<String>> _tools(String name) =>
      widget.session.queries.key(('capsules', ('tools', name)), (api) => api.capsuleTools(name));
  Future<void> loadTools(String name) async {
    if (name.isEmpty) return;
    try {
      final names = await widget.session.queries.fetch(_tools(name));
      if (mounted && capsule == name) setState(() => tools = names);
    } catch (e) {
      if (mounted && capsule == name) setState(() => error = e.toString());
    }
  }

  List<Project> projects = [];
  // Compare trimmed inputs, including incomplete numbers and JSON. Parsing the
  // definition here would prevent leaving an invalid draft.
  late final Map<String, String> _initialFields;
  late final (String, String, String, String, String, String, bool, String) _initialOptions;
  (String, String, String, String, String, String, bool, String) get _options =>
      (frequency, type, project, notify, capsule, tool, last, (weekdays.toList()..sort()).join(','));
  @override
  bool get saving => busy;
  @override
  bool get dirty =>
      _initialOptions != _options ||
      fields.entries.any((e) => e.value.text.trim() != _initialFields[e.key]?.trim());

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
    capsule = a?['name'] ?? '';
    tool = a?['tool'] ?? '';
    project = d?['project_id'] ?? '';
    notify = d?['notify'] ?? 'always';
    last = r?['last_day'] == true;
    if (frequency == 'weekly') weekdays = (r!['weekdays'] as List).cast<int>().toSet();
    final later = DateTime.now().add(const Duration(hours: 1)).toString();
    final initial = <String, Object?>{
      'Name': t == null
          ? ''
          : widget.duplicate
          ? currentMessages.scheduleCopy(t.name)
          : t.name,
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
      'Timeout': initialTimeout,
    };
    for (final entry in initial.entries) {
      fields[entry.key] = TextEditingController(text: entry.value?.toString() ?? '');
    }
    _limitsOpen = getText('End date').isNotEmpty || getText('Occurrences').isNotEmpty;
    _initialFields = fields.map((k, v) => MapEntry(k, v.text));
    _initialOptions = _options;
    protect(widget.session, SettingsDraft.schedule);
    final queries = widget.session.queries;
    projects = queries.peek(Queries.projects) ?? [];
    capsules = queries.peek(Queries.capsules) ?? [];
    if (capsule.isNotEmpty) tools = queries.peek(_tools(capsule)) ?? [];
    watchResources(widget.session, {'projects', 'capsules'}, () async {
      if (_loadingOptions) throw const RetryResource();
      await _optionsRead();
    });
    load();
  }

  bool _loadingOptions = false;
  Future<void> _optionsRead() async {
    _loadingOptions = true;
    try {
      final queries = widget.session.queries;
      final folders = await queries.fetch(Queries.projects);
      if (!mounted) return;
      final names = await queries.fetch(Queries.capsules);
      if (!mounted) return;
      setState(() {
        projects = folders;
        capsules = names;
      });
      await loadTools(capsule);
    } finally {
      _loadingOptions = false;
    }
  }

  Future<void> load() async {
    try {
      if (widget.task == null) {
        try {
          final zone = (await FlutterTimezone.getLocalTimezone()).identifier;
          if (mounted && !zoneEdited && !busy && fields['Time zone']!.text == 'UTC') {
            _initialFields['Time zone'] = zone;
            fields['Time zone']!.text = zone;
          }
        } catch (_) {
          /* The editable UTC fallback is explicit. */
        }
      }
      if (mounted && !_loadingOptions) await _optionsRead();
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

  String get _body => type == 'agent' ? 'Instructions' : 'Message';

  int? number(String key) => int.tryParse(getText(key), radix: 10);

  String? _numberError(String key, int min, int max, String message) {
    if (getText(key).isEmpty && key != 'Minutes') return null;
    final value = number(key);
    if (value == null) return context.l10n.scheduleNumberRequired(_fieldLabel(key));
    return value < min || value > max ? message : null;
  }

  bool _validDate(String value) {
    if (!RegExp(r'^\d{4}-\d{2}-\d{2}$').hasMatch(value)) return false;
    final date = DateTime.tryParse('${value}T00:00Z');
    return date != null && date.year >= 1970 && date.year <= 9998 && date.toIso8601String().startsWith(value);
  }

  Map<String, String?> _triggerErrors() {
    final l = context.l10n;
    final start = getText('Start date');
    final end = getText('End date');
    return {
      if (!_validDate(start)) 'Start date': l.errorDateRange,
      if (!RegExp(r'^(?:[01]\d|2[0-3]):[0-5]\d$').hasMatch(getText('Time'))) 'Time': l.scheduleDateHint,
      if (getText('Time zone').isEmpty) 'Time zone': l.requestRequiredField(l.scheduleTimeZone),
      if (frequency == 'interval') 'Minutes': _numberError('Minutes', 5, 525600, l.errorInterval),
      if (frequency != 'once') ...{
        if (end.isNotEmpty && (!_validDate(end) || (_validDate(start) && end.compareTo(start) < 0)))
          'End date': l.errorDateRange,
        'Occurrences': _numberError('Occurrences', 1, 1000000, l.errorOccurrences),
      },
    };
  }

  bool _validArguments() {
    try {
      final args = jsonDecode(getText('Arguments'));
      return args is Map && utf8.encode(jsonEncode(args)).length <= 32768;
    } on FormatException {
      return false;
    } on JsonUnsupportedObjectError {
      return false;
    }
  }

  Map<String, String?> _taskErrors() {
    final l = context.l10n;
    final name = getText('Name');
    final model = getText('Model ID');
    return {
      if (name.isEmpty || utf8.encode(name).length > 256) 'Name': l.errorTaskName,
      if (type == 'capsule') ...{
        if (capsule.isEmpty) 'Capsule': l.scheduleSelectCapsule,
        if (!_validArguments()) 'Arguments': l.errorCapsuleScope,
      } else if (getText(_body).isEmpty)
        _body: l.requestRequiredField(_fieldLabel(_body))
      else if (utf8.encode(getText(_body)).length > 32768)
        _body: l.errorTaskInstructions,
      if (type == 'agent' &&
          (utf8.encode(model).length > 512 || RegExp(r'[\x00-\x1f\x7f-\x9f]').hasMatch(model)))
        'Model ID': l.errorModel,
      if (type != 'reminder') 'Timeout': _numberError('Timeout', 0, 60, l.scheduleTimeoutHint),
      'Grace period': _numberError('Grace period', 0, 525600, l.errorTimeout),
    };
  }

  int get initialTimeout =>
      (widget.task?.definition['timeout_minutes'] as int?) ?? (widget.task == null ? 0 : 15);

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
    'timeout_minutes': type == 'reminder' ? initialTimeout : number('Timeout') ?? 0,
    'grace_minutes': number('Grace period'),
    'trigger': trigger(),
    'action': switch (type) {
      'capsule' => {
        'type': type,
        'name': capsule,
        if (tool.isNotEmpty) 'tool': tool,
        'args': jsonDecode(getText('Arguments')),
      },
      'reminder' => {'type': type, 'message': getText('Message')},
      _ => {
        'type': type,
        'prompt': getText('Instructions'),
        if (getText('Model ID').isNotEmpty) 'model': getText('Model ID'),
      },
    },
  };
  bool _previewing = false;
  bool get _missingDay => frequency == 'weekly' && weekdays.isEmpty;
  Future<void> submit(bool preview) => run(() async {
    if (_missingDay) return;
    _previewing = preview;
    if (preview) {
      final revision = _draftRevision;
      final times = await api.previewSchedule(trigger());
      if (mounted && revision == _draftRevision) upcoming = times;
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
    if (mounted) {
      releaseDraft();
      widget.onClose(id);
    }
  });

  void update(VoidCallback f) => setState(() {
    f();
    _draftRevision++;
    upcoming = [];
    error = null;
  });
  String _fieldLabel(String key) => switch (key) {
    'Name' => context.l10n.commonName,
    'Instructions' => context.l10n.skillsInstructions,
    'Model ID' => context.l10n.modelIdentifier,
    'Message' => context.l10n.scheduleMessage,
    'Arguments' => context.l10n.scheduleArguments,
    'Start date' => context.l10n.scheduleStartDate,
    'Time' => context.l10n.scheduleTime,
    'Time zone' => context.l10n.scheduleTimeZone,
    'Minutes' => context.l10n.scheduleMinutes,
    'End date' => context.l10n.scheduleEndDate,
    'Occurrences' => context.l10n.scheduleOccurrences,
    'Grace period' => context.l10n.scheduleGrace,
    'Timeout' => context.l10n.scheduleTimeout,
    _ => key,
  };
  Widget _group(String title, String hint, List<Widget> children) => Section(
    title: title,
    description: hint,
    child: TRSettingsForm(children: children),
  );
  Widget _endConditions(Widget Function(String, [String?]) field, String? problem) {
    final l = context.l10n;
    final date = getText('End date');
    final count = getText('Occurrences');
    final summary = [
      if (date.isNotEmpty) l.scheduleUntilValue(date),
      if (count.isNotEmpty) l.scheduleCountValue(count),
    ];
    return TRDisclosureRow(
      label: Text(l.scheduleEndConditions),
      summary: !_limitsOpen && problem != null
          ? AppText.error(problem)
          : Text(summary.isEmpty ? l.scheduleNoEnd : summary.join(' · ')),
      open: _limitsOpen,
      onOpenChange: (open) => setState(() => _limitsOpen = open),
      content: TRDividedRows(
        children: [field('End date', l.scheduleOptionalDate), field('Occurrences', l.scheduleOptionalCount)],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final triggerErrors = _triggerErrors();
    final canPreview = !_missingDay && !triggerErrors.values.any((e) => e != null);
    final errors = {...triggerErrors, ..._taskErrors()}..removeWhere((_, value) => value == null);
    final changed = dirty || widget.duplicate;
    String? feedback(String key) => changed || getText(key).isNotEmpty ? errors[key] : null;
    Widget field(String key, [String? hint]) => TRTextField(
      inlineValue: key != 'Arguments' && key != 'Model ID',
      label: _fieldLabel(key),
      controller: fields[key],
      errorText: feedback(key),
      placeholder: hint,
      onChanged: (_) => update(() {
        if (key == 'Time zone') zoneEdited = true;
      }),
    );
    final projectMap = {'': context.l10n.notesGlobal, for (final p in projects) p.id: p.name};
    return SettingsPage(
      pattern: Editing(
        dirty: changed,
        valid: canPreview && errors.isEmpty,
        label: updating ? context.l10n.scheduleSave : context.l10n.scheduleCreate,
        saveIcon: updating ? LucideIcons.save : LucideIcons.plus,
        busy: busy,
        showSaveProgress: !_previewing,
        save: () => submit(false),
      ),
      leading: widget.leading,
      heading: SettingsHeading.secondary(
        updating ? context.l10n.scheduleEdit : context.l10n.scheduleNew,
        readingColumn: true,
      ),
      error: error,
      children: [
        if (updating) AppText.secondary(context.l10n.scheduleRestart),
        TRFlowColumn.pageGroups(
          children: [
            Section.list(
              title: context.l10n.scheduleTask,
              children: [
                field('Name'),
                if (updating)
                  TRNavigationRow.staticContent(
                    label: Text(context.l10n.scheduleScope),
                    description: Text(projectMap[project] ?? context.l10n.scheduleMissingProject),
                  )
                else
                  _select(context, context.l10n.scheduleScope, project, {
                    ...projectMap,
                    if (!projectMap.containsKey(project)) project: context.l10n.scheduleMissingProject,
                  }, (v) => update(() => project = v)),
              ],
            ),
            Section(
              title: context.l10n.scheduleExecution,
              description: [
                context.l10n.scheduleSafety,
                if (type == 'capsule') context.l10n.scheduleApprove,
              ].join(' '),
              child: TRSettingsForm(
                children: [
                  _select(
                    context,
                    context.l10n.scheduleAction,
                    type,
                    {
                      'agent': context.l10n.scheduleAgent,
                      'reminder': context.l10n.scheduleReminder,
                      'capsule': context.l10n.commonCapsule,
                    },
                    (v) => update(() => type = v),
                    inlineValue: true,
                  ),
                  if (type == 'capsule') ...[
                    if (capsules.isEmpty)
                      Text(context.l10n.scheduleInstallFirst)
                    else
                      _select(
                        context,
                        context.l10n.scheduleInstalledCapsule,
                        capsule,
                        {
                          '': context.l10n.scheduleSelectCapsule,
                          if (capsule.isNotEmpty && !capsules.contains(capsule))
                            capsule: context.l10n.commonUnavailable,
                          for (final name in capsules) name: name,
                        },
                        (v) {
                          update(() {
                            capsule = v;
                            tool = '';
                            tools = v.isEmpty ? [] : widget.session.queries.peek(_tools(v)) ?? [];
                          });
                          loadTools(v);
                        },
                      ),
                    if (changed && capsules.isNotEmpty && capsule.isEmpty) AppText.error(errors['Capsule']!),
                    if (tools.isNotEmpty || tool.isNotEmpty)
                      _select(context, context.l10n.capsuleTool, tool, {
                        '': context.l10n.requestChoose,
                        if (tool.isNotEmpty && !tools.contains(tool)) tool: context.l10n.commonUnavailable,
                        for (final key in tools) key: key,
                      }, (v) => update(() => tool = v)),
                    field('Arguments', context.l10n.scheduleJson),
                  ] else ...[
                    TRTextarea(
                      label: _fieldLabel(_body),
                      controller: fields[_body],
                      errorText: feedback(_body),
                      onChanged: (_) => update(() {}),
                      minLines: 3,
                      placeholder: type == 'agent'
                          ? context.l10n.scheduleAgentHint
                          : context.l10n.scheduleReminderHint,
                    ),
                  ],
                ],
              ),
            ),
            _group(context.l10n.scheduleTitle, context.l10n.scheduleDateHint, [
              _select(
                context,
                context.l10n.scheduleFrequency,
                frequency,
                _frequencies,
                (v) => update(() => frequency = v),
                inlineValue: true,
              ),
              if (frequency == 'interval') field('Minutes', context.l10n.scheduleMinimum),
              if (frequency == 'weekly')
                TRActionGroup(
                  children: [
                    for (int i = 1; i <= 7; i++)
                      TRButton(
                        appearance: AppAction.choice(weekdays.contains(i)).appearance,
                        intent: AppAction.choice(weekdays.contains(i)).intent,
                        onPressed: () => update(() {
                          if (!weekdays.remove(i)) weekdays.add(i);
                        }),
                        child: Semantics(selected: weekdays.contains(i), child: Text(_week[i - 1])),
                      ),
                  ],
                ),
              if (_missingDay) Semantics(liveRegion: true, child: AppText.error(context.l10n.errorWeekdays)),
              if (frequency == 'monthly')
                TRNavigationRow.toggle(
                  label: Text(context.l10n.scheduleMonthEnd),
                  checked: last,
                  onChanged: (v) => update(() => last = v),
                ),
              field('Start date', 'YYYY-MM-DD'),
              field('Time', 'HH:MM'),
              field('Time zone', 'Asia/Seoul'),
              if (frequency != 'once') _endConditions(field, errors['End date'] ?? errors['Occurrences']),
              TRNavigationRow(
                disclosure: false,
                trailing: busy && _previewing ? const TRSpinner(uiSize: TRVisualSize.sm) : null,
                onPressed: busy || !canPreview ? null : () => submit(true),
                label: Text(context.l10n.schedulePreview),
              ),
              if (upcoming.isNotEmpty)
                Text(context.l10n.scheduleUpcoming((upcoming.map(_local).join('\n')).toString())),
            ]),
            Section(
              title: context.l10n.scheduleResults,
              description: context.l10n.scheduleNotificationHint,
              child: TRSettingsForm(
                children: [
                  _select(
                    context,
                    context.l10n.scheduleNotify,
                    notify,
                    {
                      'always': context.l10n.scheduleAlways,
                      'failure': context.l10n.scheduleFailureOnly,
                      'never': context.l10n.scheduleNever,
                    },
                    (v) => update(() => notify = v),
                    inlineValue: true,
                  ),
                ],
              ),
            ),
            TRSettingsForm(
              children: [
                TRDisclosureRow(
                  label: Text(context.l10n.scheduleAdvanced),
                  content: TRDividedRows(
                    children: [
                      AppText.support(
                        [
                          if (type != 'reminder') context.l10n.scheduleTimeoutHint,
                          context.l10n.scheduleGraceHelp,
                        ].join(' '),
                      ),
                      if (type == 'agent') field('Model ID', context.l10n.scheduleDefaultModel),
                      if (type != 'reminder') field('Timeout', '0'),
                      field('Grace period', context.l10n.scheduleGraceHint),
                    ],
                  ),
                ),
              ],
            ),
          ],
        ),
      ],
    );
  }
}
