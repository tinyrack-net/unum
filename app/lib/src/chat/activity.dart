import 'package:agent_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';

import '../core_client.dart';

/// One action name for the activity row and its approval card.
String? repairAction(Object? level, AppLocalizations l) => switch (level) {
  'kill_processes' => l.requestStopAgentProcesses,
  'restart' => l.requestRestartEnvironment,
  'rollback' => l.requestRestoreSnapshot,
  'rebuild' => l.requestRebuildEnvironment,
  _ => null,
};

// Only reviewed phrases belong in collapsed rows. Arguments can contain
// commands, page input, private URLs and entire generated programs.
typedef ActionLabel = ({IconData icon, String label});

ActionLabel describeAction(String name, Object? args, {AppLocalizations? messages}) {
  final l = messages ?? currentMessages;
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
        'DELETE' => l.activityDeleteDataFromAWebsite,
        'PUT' || 'PATCH' || 'POST' => l.activitySendDataToAWebsite,
        _ => l.activityContactAWebsite,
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
    'skill_install' => (LucideIcons.bookOpenText, l.activityInstallASkill),
    'skill_write' => (LucideIcons.bookOpenText, l.activitySaveASkill),
    'skill_delete' => (LucideIcons.bookOpenText, l.activityDeleteASkill),
    'browser_submit' => (LucideIcons.globe, l.activitySubmit),
    'browser_upload' => (LucideIcons.globe, l.activityUpload),
    'browser_download' => (LucideIcons.globe, l.activityDownload),
    'browser_open' => (LucideIcons.globe, l.activityOpenAWebsite),
    'browser_click' => (LucideIcons.mousePointerClick, l.activitySelectAnItemOnThePage),
    'browser_type' => (LucideIcons.textCursorInput, l.activityEnterInformationOnThePage),
    'browser_press' => (LucideIcons.keyboard, l.activityPressAKey),
    'browser_scroll' => (LucideIcons.arrowDownUp, l.activityScrollThroughThePage),
    'browser_back' => (LucideIcons.arrowLeft, l.activityReturnToThePreviousPage),
    'browser_snapshot' => (LucideIcons.globe, l.activityReadThePage),
    'browser_screenshot' => (LucideIcons.camera, l.activityCaptureThePage),
    'browser_request_help' => (LucideIcons.globe, l.activityAskForHelpInTheBrowser),
    'browser_login' => (LucideIcons.keyRound, l.activitySignInToTheWebsite),
    'browser_close' => (LucideIcons.globe, l.activityCloseTheBrowser),
    _ when name.startsWith('mcp__') => (LucideIcons.plug, _service(name, l)),
    _ => (LucideIcons.wrench, l.activityWorkOnYourRequest),
  };
  return (icon: icon, label: label);
}

String _service(String name, AppLocalizations l) {
  final parts = name.split('__');
  if (parts.length != 3 || parts[1].isEmpty) return l.activityUseAConnectedService;
  final service = switch (parts[1]) {
    'github' => 'GitHub',
    'gmail' => 'Gmail',
    final s => s[0].toUpperCase() + s.substring(1).replaceAll('_', ' '),
  };
  return switch (parts.last) {
    'list_issues' => l.activityCheckIssues(service.toString()),
    'search_messages' => l.activitySearchMessages(service.toString()),
    'create_event' => l.activityAddEvent(service.toString()),
    'send_message' => l.activitySendMessage(service.toString()),
    _ => l.commonUse(service.toString()),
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

String progressLabel(TurnActivity? activity, DateTime now, {AppLocalizations? messages}) {
  final l = messages ?? currentMessages;
  if (activity == null) return l.activityGettingStarted;
  if (activity.phase != TurnPhase.executing && now.difference(activity.updatedAt).inSeconds >= 20) {
    return l.activityWaitingForAResponse;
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
    TurnPhase.executing => l.activityWorkingOnYourRequest,
    TurnPhase.reviewing => l.activityReviewingTheResults,
    TurnPhase.responding => l.activityWritingAReply,
  };
}

String elapsed(TurnActivity? activity, DateTime now, {AppLocalizations? messages}) {
  final l = messages ?? currentMessages;
  if (activity == null) return '';
  final seconds = now.difference(activity.startedAt).inSeconds;
  if (seconds < 2) return '';
  return seconds < 60
      ? l.activitySeconds(seconds.toString())
      : l.activityMinutesSeconds((seconds ~/ 60).toString(), (seconds % 60).toString());
}
