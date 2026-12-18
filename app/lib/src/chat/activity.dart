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
    'app_list' => (LucideIcons.layers, l.activityInstalledApps),
    'app_save' => (LucideIcons.layers, l.activitySaveApp),
    'dry_run' => (
      LucideIcons.circleCheck,
      a['app'] != null || a['tests'] != null ? l.activityTestApp : l.activityTryATestRun,
    ),
    'runtime_run' => (LucideIcons.play, a['app'] != null ? l.activityRunApp : l.activityRunTheTask),
    'files_list' => (LucideIcons.folderOpen, l.activityFindSharedFiles),
    'files_read' => (LucideIcons.fileText, l.activityReadASharedFile),
    'files_write' => (LucideIcons.filePen, l.activitySaveASharedFile),
    'fetch' => (
      LucideIcons.globe,
      switch (a['method']) {
        'DELETE' => l.activityDeleteDataFromAWebsite,
        'PUT' || 'PATCH' || 'POST' => l.activitySendDataToAWebsite,
        _ => l.activityContactAWebsite,
      },
    ),
    'device_location' => (LucideIcons.mapPin, l.activityCheckYourLocation),
    'env_list' => (LucideIcons.server, l.activityFindAvailableWorkspaces),
    'env_exec' => (LucideIcons.squareTerminal, l.activityRunAWorkspaceCommand),
    'schedule_list' ||
    'schedule_get' ||
    'schedule_history' => (LucideIcons.calendarClock, l.activityCheckSchedules),
    'schedule_create' => (LucideIcons.calendarClock, l.activitySchedule),
    'schedule_run' => (LucideIcons.calendarClock, l.activityRunSchedule),
    'schedule_update' ||
    'schedule_pause' ||
    'schedule_resume' ||
    'schedule_delete' => (LucideIcons.calendarClock, l.activityManageSchedule),
    'notes_search' => (LucideIcons.notebook, l.activitySearchNotes),
    'notes_read' => (LucideIcons.notebook, l.activityReadNote),
    'notes_write' => (LucideIcons.notebook, l.activitySaveNote),
    'env_read_file' => (LucideIcons.fileText, l.activityReadAWorkspaceFile),
    'env_write_file' => (LucideIcons.filePen, l.activitySaveAWorkspaceFile),
    'env_list_dir' => (LucideIcons.folderOpen, l.activityCheckFolderContents),
    'env_status' => (LucideIcons.activity, l.activityCheckWorkspaceHealth),
    'env_snapshot' => (LucideIcons.camera, l.activityBackUpTheWorkspace),
    'env_repair' => (LucideIcons.wrench, repairAction(a['level'], l) ?? l.activityRepairTheWorkspace),
    'mcp_add' => (LucideIcons.plug, l.activityConnectAService),
    'skill_read' => (
      LucideIcons.bookOpenText,
      a['name'] == 'app-development' ? l.activityAppGuide : l.activityReviewTaskInstructions,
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
    TurnPhase.compacting => l.activityCompacting((activity.tool ?? '').toString()),
    TurnPhase.preparing => l.activityReviewingYourRequest,
    TurnPhase.reasoning => l.activityConsideringTheNextStep,
    TurnPhase.generating => switch (activity.tool) {
      'app_save' => l.activityPreparingApp,
      'dry_run' => l.activityPreparingATestRun,
      'runtime_run' => l.activityPreparingTheTask,
      'env_write_file' || 'files_write' => l.activityPreparingFileContents,
      'ask_user' => l.activityPreparingAQuestion,
      _ => l.activityPreparingTheNextAction,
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
