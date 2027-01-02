part of '../core_client.dart';

typedef ScheduleJson = Map<String, dynamic>;

class ScheduleIndex {
  ScheduleIndex(this.enabled, this.access, this.tasks, this.nextCursor);
  final String? nextCursor;
  ScheduleIndex.fromJson(ScheduleJson j)
    : nextCursor = j['next_cursor'] as String?,
      enabled = j['settings']['enabled'] as bool,
      access = j['settings']['access'] as String,
      tasks = (j['tasks'] as List).cast<ScheduleJson>().map(ScheduledTask.fromJson).toList();
  final bool enabled;
  final String access;
  final List<ScheduledTask> tasks;
}

class ScheduledTask {
  ScheduledTask.fromJson(ScheduleJson j)
    : id = j['id'] as String,
      revision = j['revision'] as int,
      definition = j['definition'] as ScheduleJson,
      state = j['state'] as String,
      next = j['next_at'] as int,
      last = j['last_state'] as String?,
      unread = j['unread'] as int;
  final String id, state;
  final String? last;
  final int revision, next, unread;
  final ScheduleJson definition;
  String get name => definition['name'] as String;
  ScheduleJson get trigger => definition['trigger'] as ScheduleJson;
  ScheduleJson get action => definition['action'] as ScheduleJson;
}

class ScheduleRun {
  final int sequence;
  ScheduleRun.fromJson(ScheduleJson j)
    : sequence = j['sequence'] as int,
      id = j['id'] as String,
      state = j['state'] as String,
      result = j['result'] as String,
      at = j['scheduled_at'] as int,
      manual = j['manual'] as bool,
      conversation = j['conversation'] as String?,
      started = j['started_at'] as int?,
      finished = j['finished_at'] as int?;
  final String id, state, result;
  final int at;
  final bool manual;
  final String? conversation;
  final int? started, finished;
}

class Note {
  Note.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      project = j['project_id'] as String?,
      title = j['title'] as String,
      content = (j['content'] ?? j['excerpt']) as String,
      revision = j['revision'] as int?;
  final String id, title, content;
  final String? project;
  final int? revision;
}

class ProjectPage {
  factory ProjectPage.fromJson(Object? body) => switch (body) {
    {'items': final List items} => ProjectPage._([
      for (final item in items) Project.fromJson(item),
    ], body['next_cursor'] as String?),
    _ => throw const FormatException('Invalid project page'),
  };
  ProjectPage._(this.items, this.nextCursor);

  final List<Project> items;
  final String? nextCursor;
}

/// A folder in an environment (mirrors `proto::client::Project`).
class Project {
  Project.fromJson(Map<String, dynamic> j)
    : id = j['id'] as String,
      name = j['name'] as String,
      env = j['env'] as String,
      path = j['path'] as String;

  final String id;
  final String name;
  final String env;
  final String path;
}
