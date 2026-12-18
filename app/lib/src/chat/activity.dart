import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';

import '../core_client.dart';
import 'request_card.dart' show repairAction;

// Only reviewed phrases belong in collapsed rows. Arguments can contain
// commands, page input, private URLs and entire generated programs.
typedef ActionLabel = ({IconData icon, String label});

ActionLabel describeAction(String name, Object? args) {
  final a = args is Map ? args : const {};
  final (icon, label) = switch (name) {
    'app_list' => (LucideIcons.layers, 'Check installed apps'),
    'app_save' => (LucideIcons.layers, 'Save the app'),
    'dry_run' => (
      LucideIcons.circleCheck,
      a['app'] != null || a['tests'] != null ? 'Test the app' : 'Try a test run',
    ),
    'runtime_run' => (LucideIcons.play, a['app'] != null ? 'Run the app' : 'Run the task'),
    'files_list' => (LucideIcons.folderOpen, 'Find shared files'),
    'files_read' => (LucideIcons.fileText, 'Read a shared file'),
    'files_write' => (LucideIcons.filePen, 'Save a shared file'),
    'fetch' => (
      LucideIcons.globe,
      switch (a['method']) {
        'DELETE' => 'Delete data from a website',
        'PUT' || 'PATCH' || 'POST' => 'Send data to a website',
        _ => 'Contact a website',
      },
    ),
    'device_location' => (LucideIcons.mapPin, 'Check your location'),
    'env_list' => (LucideIcons.server, 'Find available workspaces'),
    'env_exec' => (LucideIcons.squareTerminal, 'Run a workspace command'),
    'schedule_list' ||
    'schedule_get' ||
    'schedule_history' => (LucideIcons.calendarClock, 'Check scheduled tasks'),
    'schedule_create' => (LucideIcons.calendarClock, 'Schedule a task'),
    'schedule_run' => (LucideIcons.calendarClock, 'Run a scheduled task'),
    'schedule_update' ||
    'schedule_pause' ||
    'schedule_resume' ||
    'schedule_delete' => (LucideIcons.calendarClock, 'Manage a scheduled task'),
    'notes_search' => (LucideIcons.notebook, 'Search saved notes'),
    'notes_read' => (LucideIcons.notebook, 'Read a note'),
    'notes_write' => (LucideIcons.notebook, 'Save a note'),
    'env_read_file' => (LucideIcons.fileText, 'Read a workspace file'),
    'env_write_file' => (LucideIcons.filePen, 'Save a workspace file'),
    'env_list_dir' => (LucideIcons.folderOpen, 'Check folder contents'),
    'env_status' => (LucideIcons.activity, 'Check workspace health'),
    'env_snapshot' => (LucideIcons.camera, 'Back up the workspace'),
    'env_repair' => (LucideIcons.wrench, repairAction(a['level']) ?? 'Repair the workspace'),
    'mcp_add' => (LucideIcons.plug, 'Connect a service'),
    'skill_read' => (
      LucideIcons.bookOpenText,
      a['name'] == 'app-development' ? 'Review the app guide' : 'Review task instructions',
    ),
    'skill_install' => (LucideIcons.bookOpenText, 'Install a skill'),
    'skill_write' => (LucideIcons.bookOpenText, 'Save a skill'),
    'skill_delete' => (LucideIcons.bookOpenText, 'Delete a skill'),
    'browser_submit' => (LucideIcons.globe, 'Submit a form'),
    'browser_upload' => (LucideIcons.globe, 'Upload a shared file'),
    'browser_download' => (LucideIcons.globe, 'Download a shared file'),
    'browser_open' => (LucideIcons.globe, 'Open a website'),
    'browser_click' => (LucideIcons.mousePointerClick, 'Select an item on the page'),
    'browser_type' => (LucideIcons.textCursorInput, 'Enter information on the page'),
    'browser_press' => (LucideIcons.keyboard, 'Press a key'),
    'browser_scroll' => (LucideIcons.arrowDownUp, 'Scroll through the page'),
    'browser_back' => (LucideIcons.arrowLeft, 'Return to the previous page'),
    'browser_snapshot' => (LucideIcons.globe, 'Read the page'),
    'browser_screenshot' => (LucideIcons.camera, 'Capture the page'),
    'browser_request_help' => (LucideIcons.globe, 'Ask for help in the browser'),
    'browser_login' => (LucideIcons.keyRound, 'Sign in to the website'),
    'browser_close' => (LucideIcons.globe, 'Close the browser'),
    _ when name.startsWith('mcp__') => (LucideIcons.plug, _service(name)),
    _ => (LucideIcons.wrench, 'Work on your request'),
  };
  return (icon: icon, label: label);
}

String _service(String name) {
  final parts = name.split('__');
  if (parts.length != 3 || parts[1].isEmpty) return 'Use a connected service';
  final service = switch (parts[1]) {
    'github' => 'GitHub',
    'gmail' => 'Gmail',
    final s => s[0].toUpperCase() + s.substring(1).replaceAll('_', ' '),
  };
  return switch (parts.last) {
    'list_issues' => 'Check issues on $service',
    'search_messages' => 'Search messages in $service',
    'create_event' => 'Add an event to $service',
    'send_message' => 'Send a message via $service',
    _ => 'Use $service',
  };
}

Object? detailArguments(String name, Object? value) {
  if (value is List) return value.map((v) => detailArguments(name, v)).toList();
  if (value is! Map) return value;
  return value.map((key, v) {
    final field = key.toString().toLowerCase().replaceAll('-', '_');
    final sensitive =
        (name == 'browser_type' && field == 'text') ||
        const {
          'authorization',
          'cookie',
          'set_cookie',
          'password',
          'secret',
          'api_key',
          'x_api_key',
          'token',
          'access_token',
          'refresh_token',
        }.contains(field);
    return MapEntry(key, sensitive ? '••••••' : detailArguments(name, v));
  });
}

String progressLabel(TurnActivity? activity, DateTime now) {
  if (activity == null) return 'Getting started…';
  if (activity.phase != TurnPhase.executing && now.difference(activity.updatedAt).inSeconds >= 20) {
    return 'Waiting for a response…';
  }
  return switch (activity.phase) {
    TurnPhase.compacting => 'Compacting conversation… ${activity.tool ?? ''}',
    TurnPhase.preparing => 'Reviewing your request…',
    TurnPhase.reasoning => 'Considering the next step…',
    TurnPhase.generating => switch (activity.tool) {
      'app_save' => 'Preparing the app…',
      'dry_run' => 'Preparing a test run…',
      'runtime_run' => 'Preparing the task…',
      'env_write_file' || 'files_write' => 'Preparing file contents…',
      'ask_user' => 'Preparing a question…',
      _ => 'Preparing the next action…',
    },
    TurnPhase.executing => 'Working on your request…',
    TurnPhase.reviewing => 'Reviewing the results…',
    TurnPhase.responding => 'Writing a reply…',
  };
}

String elapsed(TurnActivity? activity, DateTime now) {
  if (activity == null) return '';
  final seconds = now.difference(activity.startedAt).inSeconds;
  if (seconds < 2) return '';
  return seconds < 60 ? '${seconds}s' : '${seconds ~/ 60}m ${seconds % 60}s';
}
