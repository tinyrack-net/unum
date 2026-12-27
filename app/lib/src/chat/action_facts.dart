import 'dart:convert';

import 'package:material_ui/material_ui.dart';
import 'package:timezone/data/latest.dart' as zones;
import 'package:timezone/timezone.dart' as tz;
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../l10n/localization.dart';
import '../text_roles.dart';
import '../code_highlighter.dart';
import 'chat_markdown.dart';

/// The approval and transcript use the same literal values. Do not execute,
/// interpret Markdown, or infer the safety of a shell program from its text.
class ActionFacts extends StatelessWidget {
  const ActionFacts({required this.tool, required this.arguments, super.key});
  final String tool;
  final Object? arguments;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final data = arguments;
    final shell = tool == 'env_exec' || tool == 'shell';
    final commandKey = tool == 'shell' ? 'command' : 'cmd';
    final command = shell && data is Map ? data[commandKey] : null;
    final facts = _Facts(l, tool);
    final fields = <Widget>[];
    void field(String key, String value) {
      fields.add(
        Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRLayoutGap.caption,
          children: [AppText.support(key), AppText.selectableDetail(value)],
        ),
      );
    }

    // Keep shell input out of the metadata renderer, including for commands
    // with additional parameters. The clipboard receives the unmodified text.
    if (command is String) {
      fields.add(
        ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: TRMeasurements.measureLg),
          child: SingleChildScrollView(
            child: TRCodeBlock(
              code: command,
              inset: true,
              wrap: true,
              trailing: CopyIconButton(text: command),
            ),
          ),
        ),
      );
    }
    if (data is Map && data.isEmpty) return const SizedBox.shrink();
    final values = data is Map
        ? <String, Object?>{
            for (final entry in data.entries)
              if (!(command is String && entry.key == commandKey) &&
                  !(entry.key == 'env' &&
                      tool == 'env_exec' &&
                      entry.value is String &&
                      (entry.value as String).trim().isNotEmpty))
                entry.key.toString(): entry.value,
          }
        : data;
    if (values is! Map || values.isNotEmpty) {
      final rows = facts.rows(values).take(41).toList();
      if (rows.length > 40) {
        // An unusual payload still needs full review, not a silent prefix.
        fields.add(AppText.warning(l.factMore));
        fields.add(
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: TRMeasurements.measureLg),
            child: SingleChildScrollView(
              child: AppText.selectableDetail(facts.rows(values).map((e) => '${e.$1}: ${e.$2}').join('\n')),
            ),
          ),
        );
      } else {
        for (final (key, value) in rows) {
          if (facts.runtime && key == l.factCode) {
            fields.add(
              TRDisclosureButton(
                label: Text(l.factCode),
                content: CodeBlock(text: value, language: 'javascript', wrap: true),
              ),
            );
          } else if (value.length > 500 || value.split('\n').length > 8) {
            fields.add(
              TRFlowColumn.related(
                children: [
                  AppText.hintLabel(key),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: TRMeasurements.measureLg),
                    child: SingleChildScrollView(child: AppText.selectableDetail(value)),
                  ),
                ],
              ),
            );
          } else {
            field(key, value);
          }
        }
      }
    }
    return facts.schedule ? TRFlowColumn.related(children: fields) : TRFlowColumn.group(children: fields);
  }
}

class _Facts {
  _Facts(this.l, this.tool);
  final AppLocalizations l;
  final String tool;
  bool get schedule => tool.startsWith('schedule_');
  bool get runtime => tool == 'runtime_run' || tool == 'dry_run';
  String label(String key, {bool history = false}) => switch (key) {
    'env' when tool.startsWith('env_') || tool.startsWith('file_') || tool == 'shell' => l.projectEnvironment,
    'ref' when history && tool.startsWith('browser_') => l.factElement,
    'query' when history => l.factQuery,
    'cwd' => l.factFolder,
    'stdin' => l.factInput,
    'timeout_sec' => l.factTimeout,
    'name' => l.commonName,
    'source' => l.factSource,
    'path' => l.factPath,
    'file' => l.factFile,
    'url' => l.factDestination,
    'method' => l.factMethod,
    'to' when tool.contains('send_message') => l.factRecipient,
    'subject' => l.factSubject,
    'body' || 'content' || 'text' => l.factContent,
    'code' when runtime => l.factCode,
    'read' => l.factAccessRead,
    'write' => l.factAccessWrite,
    'fetch' => l.factWeb,
    'calls' => l.capsuleTools,
    'args' => l.mcpArguments,
    'message' => l.scheduleMessage,
    'id' => l.factId,
    'prompt' => l.skillsInstructions,
    'model' => l.modelName,
    'tool' => l.reviewTool,
    'next_run' => l.factNext,
    'frequency' => l.scheduleFrequency,
    'date' when schedule => l.scheduleStartDate,
    'timezone' => l.scheduleTimeZone,
    'weekdays' => l.factDays,
    'last_day' => l.scheduleMonthEnd,
    'time' => l.scheduleTime,
    'minutes' => l.scheduleMinutes,
    'until' => l.scheduleEndDate,
    'count' when schedule => l.scheduleOccurrences,
    'notify' => l.scheduleNotify,
    'project_id' => l.scheduleScope,
    'grace_minutes' => l.factGrace,
    'timeout_minutes' => l.factLimit,
    'type' when schedule => l.scheduleAction,
    _ => key,
  };

  String value(String key, Object? raw) {
    if (raw == null) return l.factNone;
    if (raw is bool) return raw ? l.factYes : l.factNo;
    if (raw == '') return l.factValueEmpty;
    if (!schedule) return '$raw';
    if (key == 'next_run' && raw is String && raw.endsWith('Z')) {
      final date = DateTime.tryParse(raw);
      if (date != null) {
        return date
            .toIso8601String()
            .replaceFirst('T', ' ')
            .replaceFirst('.000Z', ' UTC')
            .replaceFirst('Z', ' UTC');
      }
    }
    return switch ((key, raw)) {
      ('frequency', 'daily') => l.frequencyDaily,
      ('frequency', 'weekly') => l.frequencyWeekly,
      ('frequency', 'monthly') => l.frequencyMonthly,
      ('frequency', 'once') => l.frequencyOnce,
      ('frequency', 'interval') => l.frequencyInterval,
      ('type', 'reminder') => l.scheduleReminder,
      ('type', 'agent') => l.scheduleAgent,
      ('type', 'capsule') => l.commonCapsule,
      ('notify', 'always') => l.scheduleAlways,
      ('notify', 'failure') => l.scheduleFailureOnly,
      ('notify', 'never') => l.scheduleNever,
      ('timeout_minutes', 0) => l.factUnlimited,
      ('weekdays', final int day) when day >= 1 && day <= 7 => [
        l.weekdayMon,
        l.weekdayTue,
        l.weekdayWed,
        l.weekdayThu,
        l.weekdayFri,
        l.weekdaySat,
        l.weekdaySun,
      ][day - 1],
      _ => '$raw',
    };
  }

  // Use the task zone, not the phone's current offset. A server with a newer
  // zone database can supply an unknown name; keep the explicit UTC then.
  String nextRun(Object? instant, Object? zone) {
    if (instant is String && zone is String) {
      final time = DateTime.tryParse(instant);
      if (time != null && time.isUtc) {
        if (!tz.timeZoneDatabase.isInitialized) zones.initializeTimeZones();
        final location = tz.timeZoneDatabase.locations[zone];
        if (location != null) {
          final local = tz.TZDateTime.from(time, location);
          String two(int n) => n.toString().padLeft(2, '0');
          final seconds = local.second == 0 ? '' : ':${two(local.second)}';
          return '${local.year}-${two(local.month)}-${two(local.day)} ${two(local.hour)}:${two(local.minute)}$seconds ($zone)';
        }
      }
    }
    return value('next_run', instant);
  }

  // Only consume recognized fields from the scheduler envelope. Unknown
  // parameters still go through the ordinary review path.
  Iterable<(String, String)> scheduleRows(Map envelope) sync* {
    final task = Map.of(envelope.remove('task') as Map)
      ..removeWhere((k, v) => v == null && k != 'project_id');
    final name = task.remove('name');
    if (name != null && (name is! String || name.trim().isEmpty)) {
      yield (l.commonName, value('name', name));
    }
    final zone = task['trigger'] is Map ? task['trigger']['timezone'] : null;
    if (task['trigger'] case final Map trigger when trigger.isNotEmpty) {
      task.remove('trigger');
      yield* triggerRows(trigger);
    }
    if (envelope.containsKey('next_run')) yield (l.factNext, nextRun(envelope.remove('next_run'), zone));

    final action = task['action'] is Map ? Map.of(task.remove('action') as Map) : null;
    final metadata = <(String, String)>[
      if (action != null && action.containsKey('type'))
        (l.scheduleAction, value('type', action.remove('type'))),
      if (task.containsKey('project_id'))
        (
          l.scheduleScope,
          task['project_id'] == null ? l.notesGlobal : value('project_id', task['project_id']),
        ),
      if (task.containsKey('notify')) (l.scheduleNotify, value('notify', task.remove('notify'))),
    ];
    task.remove('project_id');
    if (metadata.isNotEmpty) yield combined(metadata);
    final limits = <(String, String)>[
      if (task.containsKey('timeout_minutes'))
        (
          task['timeout_minutes'] == 0 ? l.scheduleTimeout : l.factLimit,
          value('timeout_minutes', task.remove('timeout_minutes')),
        ),
      if (task.containsKey('grace_minutes'))
        (l.factGrace, value('grace_minutes', task.remove('grace_minutes'))),
    ];
    if (limits.isNotEmpty) yield combined(limits);
    if (action != null) {
      // Capsule arguments are user data, not scheduler fields. Keep keys,
      // types and nesting literal.
      if (action.containsKey('model') && action['model'] == null) {
        action.remove('model');
        yield (l.modelName, l.scheduleDefaultModel);
      }
      final hasArgs = action.containsKey('args');
      final args = action.remove('args');
      if (action.isNotEmpty) yield* rows(action, key: 'action');
      if (hasArgs) {
        yield* literalRows(args, l.scheduleArguments);
      }
    }
    if (task.isNotEmpty) yield* rows(task, key: 'task');
    if (envelope.isNotEmpty) yield* rows(envelope, key: 'envelope');
  }

  // A capsule can define arbitrary keys, including scheduler-like names.
  Iterable<(String, String)> literalRows(Object? data, String path) sync* {
    if (data is Map && data.isNotEmpty) {
      for (final e in data.entries) {
        yield* literalRows(e.value, '$path › ${e.key}');
      }
    } else if (data is List && data.isNotEmpty) {
      for (final (i, v) in data.indexed) {
        yield* literalRows(v, '$path ${i + 1}');
      }
    } else {
      yield (path, data is List || data is Map ? l.factNone : value('', data));
    }
  }

  (String, String) combined(List<(String, String)> fields) => (
    fields.first.$1,
    [fields.first.$2, for (final (label, text) in fields.skip(1)) '$label: $text'].join(' · '),
  );

  Iterable<(String, String)> triggerRows(Map raw) sync* {
    final trigger = Map.of(raw)
      ..removeWhere(
        (k, v) => v == null || k == 'last_day' && v == false || k == 'weekdays' && v is List && v.isEmpty,
      );
    final frequency = trigger.remove('frequency');
    final when = <String>[];
    if (frequency == 'interval' && trigger['minutes'] is int && trigger['date'] is String) {
      when.add(l.scheduleEvery('${trigger.remove('minutes')}', trigger.remove('date') as String));
    } else if (frequency == 'monthly' && trigger['last_day'] == true) {
      trigger.remove('last_day');
      when.add(l.scheduleMonthEnd);
    } else if (frequency != null) {
      when.add(value('frequency', frequency));
    }
    if (trigger['weekdays'] case final List days when days.every((d) => d is int)) {
      trigger.remove('weekdays');
      when.add(days.map((d) => value('weekdays', d)).join(', '));
    }
    if (trigger['time'] is String && trigger['timezone'] is String) {
      when.add("${trigger.remove('time')} (${trigger.remove('timezone')})");
    }
    if (when.isNotEmpty) yield (l.scheduleFrequency, when.join(' · '));
    final ends = [
      if (trigger['until'] is String) l.scheduleUntilValue(trigger.remove('until') as String),
      if (trigger['count'] is int) l.scheduleCountValue('${trigger.remove('count')}'),
      if (const {'daily', 'weekly', 'monthly', 'interval'}.contains(frequency) &&
          raw['until'] == null &&
          raw['count'] == null)
        l.factNoEnd,
    ];
    if (trigger.containsKey('date')) {
      yield (l.scheduleStartDate, [value('date', trigger.remove('date')), ...ends].join(' · '));
    } else if (ends.isNotEmpty) {
      yield (l.scheduleEndConditions, ends.join(' · '));
    }
    if (trigger.isNotEmpty) yield* rows(trigger, key: 'trigger');
  }

  Iterable<(String, String)> rows(Object? raw, {String prefix = '', String key = ''}) sync* {
    if (raw is Map && raw.isNotEmpty) {
      if (schedule && key.isEmpty && prefix.isEmpty) {
        final envelope = Map.of(raw)
          ..removeWhere((k, v) => v == null && const {'id', 'task', 'next_run'}.contains(k));
        if (envelope['task'] is Map) {
          yield* scheduleRows(envelope);
        } else if (envelope.isNotEmpty) {
          yield* rows(envelope, key: 'envelope');
        }
        return;
      }
      for (final e in raw.entries) {
        final name = e.key.toString();
        final v = e.value;
        if (runtime && name == 'script' && v is Map && v.isNotEmpty && prefix.isEmpty) {
          yield* rows(v, key: name);
          continue;
        }
        if (runtime && key == 'script' && (v == null || v == '' || v is List && v.isEmpty)) continue;
        if (runtime && key.isEmpty && v == null && const {'args', 'tool', 'capsule'}.contains(name)) continue;
        if (runtime && key.isEmpty && name == 'modules' && v is Map && v.isEmpty) continue;
        final title = label(name);
        yield* rows(v, prefix: prefix.isEmpty ? title : '$prefix › $title', key: name);
      }
    } else if (raw is List && raw.isNotEmpty) {
      if (const {'weekdays', 'read', 'write', 'calls'}.contains(key) &&
          raw.every((v) => v is String || v is int)) {
        yield (prefix, raw.map((v) => value(key, v)).join(' · '));
      } else {
        for (final (i, v) in raw.indexed) {
          yield* rows(v, prefix: '$prefix ${i + 1}', key: key);
        }
      }
    } else {
      yield (prefix.isEmpty ? l.mcpValue : prefix, raw is List || raw is Map ? l.factNone : value(key, raw));
    }
  }
}

/// Everything one call sent and received, exactly as the agent saw it: nothing
/// masked, shortened, translated or left out. Only labels are localized.
class ActionDetails extends StatelessWidget {
  const ActionDetails({
    required this.tool,
    required this.arguments,
    required this.output,
    this.status,
    super.key,
  });
  final String tool;
  final Object? arguments;
  final String? output;
  final String? status;

  static const _json = JsonEncoder.withIndent('  ');

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final facts = _Facts(l, tool);
    final args = arguments;
    final rest = args is Map ? Map<Object?, Object?>.of(args) : <Object?, Object?>{};
    String? take(Map<Object?, Object?> from, String key) {
      final value = from[key];
      if (value is! String || value.isEmpty) return null;
      from.remove(key);
      return value;
    }

    var code = take(rest, 'cmd') ?? take(rest, 'command') ?? take(rest, 'code');
    if (code == null && rest['script'] is Map) {
      final script = Map<Object?, Object?>.of(rest['script']! as Map);
      code = take(script, 'code');
      if (script.isEmpty) {
        rest.remove('script');
      } else {
        rest['script'] = script;
      }
    }
    // Where a command ran reads as one line under the title.
    final shell = tool == 'env_exec' || tool == 'shell';
    final place = [
      if (shell) ...[?take(rest, 'env'), ?take(rest, 'cwd')],
    ];
    final rows = <(String, String)>[];
    final blocks = <(String, String)>[];
    for (final MapEntry(:key, :value) in rest.entries) {
      final structured = value is Map && value.isNotEmpty || value is List && value.isNotEmpty;
      final text = structured
          ? _json.convert(value)
          : value is String && value.isNotEmpty
          ? value
          : jsonEncode(value);
      final long = structured || text.length > 200 || text.contains('\n');
      (long ? blocks : rows).add((facts.label('$key', history: true), text));
    }
    final result = output;
    final pending = result == null;
    // Every literal, sent or received, uses the same block: its name and copy
    // command in the header, the whole text below.
    Widget block(String title, String text, {String? language, String? placeholder}) => TRCodeBlock(
      title: title,
      code: text,
      language: language,
      highlighter: language != null && text.length <= _highlightLimit
          ? codeHighlighter(context.tinyrackTheme)
          : null,
      placeholder: placeholder,
      inset: true,
      wrap: true,
      trailing: text.isEmpty ? null : CopyIconButton(text: text, label: '${l.commonCopy} · $title'),
    );
    return TRFlowColumn.group(
      children: [
        if (status != null || place.isNotEmpty) AppText.support([?status, ...place].join(' · ')),
        if (rows.isNotEmpty) _ArgumentRows(rows),
        if (code != null)
          block(
            shell ? l.mcpCommand : l.reviewSourceCode,
            code,
            language: switch (tool) {
              'env_exec' || 'shell' => 'bash',
              'mcp__bifrost__executeToolCode' => 'python',
              'runtime_run' || 'dry_run' => 'javascript',
              _ => null,
            },
          ),
        if (args is! Map && args != null) block(l.factToolInput, jsonEncode(args)),
        for (final (label, text) in blocks) block(label, text, language: _languageOf(text)),
        block(
          l.scheduleResults,
          result ?? '',
          language: _languageOf(result ?? ''),
          placeholder: pending ? l.chatRunning : l.chatNoOutput,
        ),
      ],
    );
  }

  static const _highlightLimit = 4000;

  /// Color only. The text itself is never reformatted.
  static String? _languageOf(String text) => text.trimLeft().startsWith(RegExp(r'[\[{]')) ? 'json' : null;
}

class _ArgumentRows extends StatelessWidget {
  const _ArgumentRows(this.rows);
  final List<(String, String)> rows;

  @override
  Widget build(BuildContext context) {
    return Table(
      columnWidths: const {
        0: MinColumnWidth(IntrinsicColumnWidth(), FractionColumnWidth(0.33)),
        1: FixedColumnWidth(TRLayoutGap.inline),
      },
      children: [
        for (final (index, row) in rows.indexed) ...[
          if (index != 0)
            const TableRow(
              children: [
                SizedBox(height: TRLayoutGap.caption),
                SizedBox.shrink(),
                SizedBox.shrink(),
              ],
            ),
          TableRow(
            children: [AppText.support(row.$1), const SizedBox.shrink(), AppText.selectableDetail(row.$2)],
          ),
        ],
      ],
    );
  }
}
