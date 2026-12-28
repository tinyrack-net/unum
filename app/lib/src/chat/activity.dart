import 'package:unum_app/src/l10n/localization.dart';
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';

import '../core_client.dart';

// Only reviewed phrases belong in collapsed rows. Arguments can contain
// commands, page input, private URLs and entire generated programs.
typedef ActionLabel = ({IconData icon, String label});

ActionLabel describeAction(String name, Object? args, {AppLocalizations? messages}) {
  final l = messages ?? currentMessages;
  final a = args is Map ? args : const {};
  final (icon, label) = switch (name) {
    'capsule_capture' => (LucideIcons.camera, l.activityCaptureCapsule),
    'capsule_delete' => (LucideIcons.trash2, '${l.commonCapsule} · ${l.commonDelete}'),
    'capsule_save' => (LucideIcons.box, l.activitySaveCapsule),
    'capsule_preview' => (LucideIcons.circleCheck, l.activityPreviewCapsule),
    'capsule_list' => (LucideIcons.layers, l.activityInstalledCapsules),
    'capsule_read' || 'capsule_info' || 'capsule_validate' => (LucideIcons.layers, l.commonCapsule),
    'capsule_create' ||
    'capsule_write' ||
    'capsule_edit' ||
    'capsule_delete_file' => (LucideIcons.layers, l.activityEditCapsule),
    _ when name.startsWith('capsule__') => (LucideIcons.play, l.activityRunCapsule),
    'dry_run' => (LucideIcons.circleCheck, a['capsule'] != null ? l.activityTestCapsule : l.activityTestCode),
    'runtime_run' => (LucideIcons.play, a['capsule'] != null ? l.activityRunCapsule : l.activityRunCode),
    'file_copy' => (LucideIcons.copy, l.filesCopy),
    'file_list' => (LucideIcons.folderOpen, l.activityFindSharedFiles),
    'file_read' => (LucideIcons.fileText, l.activityReadASharedFile),
    'file_write' => (LucideIcons.filePen, l.activityCreateTextFile),
    'file_edit' => (LucideIcons.copy, l.activityEditFileCopy),
    'file_preview' => (LucideIcons.eye, l.activityPreviewFile),
    'file_send' => (LucideIcons.filePen, l.activitySaveASharedFile),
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
    'read' => (LucideIcons.fileText, l.factRead),
    'write' => (LucideIcons.filePen, l.factWriting),
    'shell' || 'env_exec' => (LucideIcons.squareTerminal, l.activityRunAWorkspaceCommand),
    'schedule_list' ||
    'schedule_get' ||
    'schedule_history' => (LucideIcons.calendarClock, l.activityCheckSchedules),
    'schedule_create' => (LucideIcons.calendarClock, l.activitySchedule),
    'schedule_run' => (LucideIcons.calendarClock, l.activityRunSchedule),
    'schedule_update' ||
    'schedule_pause' ||
    'schedule_resume' ||
    'schedule_delete' => (LucideIcons.calendarClock, l.activityManageSchedule),
    'chats_search' => (LucideIcons.messagesSquare, l.activitySearchChats),
    'chats_read' => (LucideIcons.messagesSquare, l.activityReadChat),
    'notes_search' => (LucideIcons.notebook, l.activitySearchNotes),
    'notes_read' => (LucideIcons.notebook, l.activityReadNote),
    'notes_write' => (LucideIcons.notebook, l.activitySaveNote),
    'agent_read' => (LucideIcons.bot, l.activityReadAgents),
    'instructions_read' => (LucideIcons.scrollText, l.activityReadInstructions),
    'instructions_write' => (LucideIcons.scrollText, l.activityEditInstructions),
    'env_read_file' => (LucideIcons.fileText, l.activityReadAWorkspaceFile),
    'env_write_file' => (LucideIcons.filePen, l.activitySaveAWorkspaceFile),
    'env_list_dir' => (LucideIcons.folderOpen, l.activityCheckFolderContents),
    'mcp_add' => (LucideIcons.plug, l.activityConnectAService),
    'skill_read' => (LucideIcons.bookOpenText, l.activityReadSkill),
    'skill_list' => (LucideIcons.bookOpenText, l.activityListSkills),
    'skill_tree' => (LucideIcons.bookOpenText, l.activitySkillTree),
    'skill_write' || 'skill_edit' || 'skill_move' => (LucideIcons.bookOpenText, l.activitySaveASkill),
    'skill_delete' => (LucideIcons.bookOpenText, l.activityDeleteASkill),
    'browser_upload' => (LucideIcons.upload, l.filesUpload),
    'browser_download' => (LucideIcons.download, l.chatDownload),
    'browser_popup' => (LucideIcons.externalLink, l.browserPopupLabel),
    'browser_open' => (LucideIcons.globe, l.activityOpenAWebsite),
    'browser_click' => (LucideIcons.mousePointerClick, l.activitySelectAnItemOnThePage),
    'browser_dialog' => (
      LucideIcons.globe,
      switch (a['action']) {
        'accept' => l.browserDialogAccept,
        'dismiss' => l.browserDialogDismiss,
        _ => l.browserDialogStatus,
      },
    ),
    'browser_select' => (LucideIcons.listChecks, l.activityChooseAnOptionOnThePage),
    'browser_blockers' => (LucideIcons.search, l.browserBlockers),
    'browser_resolve' => (LucideIcons.mousePointerClick, l.browserResolve),
    'browser_wait' => (LucideIcons.clock, a['clear'] == true ? l.browserWaitClear : l.activityWaitForThePage),
    'browser_type' => (LucideIcons.textCursorInput, l.activityEnterInformationOnThePage),
    'browser_press' => (LucideIcons.keyboard, l.activityPressAKey),
    'browser_scroll' => (LucideIcons.arrowDownUp, l.activityScrollThroughThePage),
    'browser_back' => (LucideIcons.arrowLeft, l.activityReturnToThePreviousPage),
    'browser_snapshot' => (LucideIcons.globe, l.activityReadThePage),
    'browser_screenshot' => (LucideIcons.camera, l.activityCaptureThePage),
    'browser_request_help' => (LucideIcons.globe, l.activityAskForHelpInTheBrowser),
    'browser_fill_secret' => (LucideIcons.keyRound, l.activitySignInToTheWebsite),
    'browser_enter_code' => (LucideIcons.shieldCheck, l.activityEnterAVerificationCode),
    'browser_close' => (LucideIcons.globe, l.activityCloseTheBrowser),
    _ when name.startsWith('envmcp__') => (LucideIcons.plug, name.split('__').skip(1).join(' · ')),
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

/// What a step worked on, in one line of its literal input. Files go by name;
/// the panel shows every value in full.
String? stepTarget(Object? args, {String? tool}) {
  if (args is! Map) return null;
  String? line(Object? value) {
    if (value is! String && value is! num) return null;
    final first = '$value'.split('\n').map((s) => s.trim()).where((s) => s.isNotEmpty).firstOrNull;
    return first == null || first.length <= 300 ? first : first.substring(0, 300);
  }

  // Skill contents and relative file paths are not the skill's identity.
  if (tool == 'skill_list') return null;
  if (tool != null && tool.startsWith('skill_')) return line(args['name']);
  if (line(args['cmd'] ?? args['command']) case final command?) return command;
  if (line(args['path']) case final path?) {
    return path.split(RegExp(r'[/\\]')).where((s) => s.isNotEmpty).lastOrNull ?? path;
  }
  for (final key in const ['url', 'query', 'text', 'title', 'name', 'capsule', 'code']) {
    if (line(args[key]) case final value?) return value;
  }
  if (args['script'] case final Map script) return line(script['code']);
  return args.values.map(line).nonNulls.firstOrNull;
}

String progressLabel(TurnActivity? activity, DateTime now, {AppLocalizations? messages}) {
  final l = messages ?? currentMessages;
  if (activity == null) return l.activityGettingStarted;
  if (activity.phase != TurnPhase.executing &&
      activity.phase != TurnPhase.compacting &&
      now.difference(activity.updatedAt).inSeconds >= 20) {
    return l.activityWaitingForAResponse;
  }
  return switch (activity.phase) {
    TurnPhase.compacting => l.activityCompacting((activity.tool ?? '').toString()),
    TurnPhase.preparing => l.activityReviewingYourRequest,
    TurnPhase.reasoning => l.chatThinking,
    TurnPhase.generating => switch (activity.tool) {
      'capsule_create' || 'capsule_edit' || 'capsule_write' => l.activityPreparingCapsule,
      'capsule_save' => l.activityPreparingFileContents,
      'capsule_preview' || 'capsule_capture' || 'dry_run' => l.activityPreparingCodeTest,
      'runtime_run' => l.activityPreparingCodeRun,
      'env_write_file' || 'file_write' || 'file_edit' || 'file_send' => l.activityPreparingFileContents,
      'ask_user' => l.activityPreparingAQuestion,
      _ => l.activityPreparingTheNextAction,
    },
    TurnPhase.executing => l.activityWorkingOnYourRequest,
    TurnPhase.reviewing => l.activityReviewingTheResults,
    TurnPhase.responding => l.activityWritingAReply,
  };
}

/// Time since [start], such as the start of a single tool call. Empty when
/// unknown or under ten seconds.
String elapsed(DateTime? start, DateTime now, {AppLocalizations? messages}) {
  final l = messages ?? currentMessages;
  if (start == null) return '';
  final seconds = now.difference(start).inSeconds;
  if (seconds < 10) return '';
  return seconds < 60
      ? l.activitySeconds(seconds.toString())
      : l.activityMinutesSeconds((seconds ~/ 60).toString(), (seconds % 60).toString());
}
