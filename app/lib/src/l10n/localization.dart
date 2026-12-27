import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'generated/app_localizations.dart';
export 'generated/app_localizations.dart';

// material_ui uses different delegate types from the SDK's legacy Material library.
const appDelegates = [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates];

// Native menus and device services run outside the widget tree.
AppLocalizations currentMessages = lookupAppLocalizations(const Locale('en'));

extension LocalizationContext on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this);
}

extension LocalizedMessages on AppLocalizations {
  String statusLabel(String status) => switch (status) {
    'needs_attention' => statusAttention,
    'all' => statusAll,
    'active' => statusActive,
    'queued' => statusQueued,
    'running' => chatRunning,
    'waiting_for_approval' => statusWaiting,
    'blocked' => statusBlocked,
    'completed' => capsulesCompleted,
    'failed' => chatFailed,
    'cancelled' => chatCancelled,
    'limit_reached' => statusLimit,
    'interrupted' => statusInterrupted,
    'paused' => statusPaused,
    'skipped' => statusSkipped,
    'missed' => statusMissed,
    'timed_out' => statusTimedOut,
    'succeeded' || 'success' => statusSuccess,
    'pending' => statusPending,
    'stopped' => chatStopped,
    _ => status.replaceAll('_', ' '),
  };

  String relativeTime(DateTime time) {
    final age = DateTime.now().difference(time);
    if (age.inMinutes < 1) return settingsJustNow;
    if (age.inHours < 1) return timeMinutesAgo(age.inMinutes.toString());
    if (age.inDays < 1) return timeHoursAgo(age.inHours.toString());
    return timeDaysAgo(age.inDays.toString());
  }

  // Older servers only return English messages. Preserve unknown diagnostics.
  String serverError(String message) => switch (message) {
    "A website dialog interrupted the refresh. Run the tool from chat." => capsuleRefreshErrorDialog,
    "Your permissions ask before a step of this refresh. Run it from a chat to answer." =>
      capsuleRefreshErrorAsk,
    "The refresh took too long and was stopped." => capsuleRefreshErrorTimeout,
    "The page is outside the sites approved for this refresh." => capsuleRefreshErrorOutside,
    "The capsule's data changed during the refresh. The new data was kept and the result was not saved." =>
      capsuleRefreshErrorConflict,
    "Unum is busy with other programs. Try again later." => capsuleRefreshErrorBusy,
    "A tool this refresh needs is unavailable or blocked by your permissions." => capsuleRefreshErrorTool,
    "The refresh failed. Run its tool from a chat to see details." => capsuleRefreshErrorRun,
    'No goal to change.' || 'No goal to change' => goalMissing,
    'No goal to resume.' || 'No goal to resume' => goalNoResume,
    'Clear the existing goal first' => goalExists,
    'Goal changed during confirmation' => goalChanged,
    'Replacing an unfinished goal requires user confirmation' => goalConfirmationRequired,
    'Goal is not resumable' => goalNotResumable,
    'Goal is not active' => goalNotActive,
    'A goal needs an objective of 1–16384 characters.' => goalLength,
    'Paused by user' => goalPausedByUser,
    'Stopped by user' => goalStoppedByUser,
    'Goal tool unavailable' => goalUnavailable,
    'Goal turn failed' => goalFailed,
    'Goal turn ended without a final report' => goalIncomplete,
    'Server restarted during this turn. Check any side effects before retrying.' => goalInterrupted,
    'Queue changed. Try again.' || 'Message no longer queued' || 'Invalid queue position' => chatQueueChanged,
    'Queue is full' => chatQueueFull,
    'Conversation unavailable' => errorConversation,
    "Sign-in denied or expired" => authDenied,
    "Identity provider unavailable" => authUnavailable,
    "Too many sign-in attempts" => authRateLimit,
    "Invalid date range" => errorDateRange,
    "Invalid occurrence count" => errorOccurrences,
    "Interval must be 5–525600 minutes" => errorInterval,
    "Select weekdays (1–7)" => errorWeekdays,
    "No valid time on this date" => errorDateTime,
    "No matching calendar date" => errorCalendar,
    "No occurrences remaining" => errorNoRuns,
    "Choose a future schedule" => errorFuture,
    "Enter a task name" => errorTaskName,
    "No safe checkpoint. Check the last action before continuing." => resumeUnavailable,
    "Timeout must be 0 (unlimited) or 1–60 minutes" => scheduleTimeoutHint,
    "Invalid timeout or grace period" => errorTimeout,
    "Project unavailable" => errorScope,
    "Invalid model" => errorModel,
    "Capsules require JSON object arguments" => errorCapsuleScope,
    "Enter instructions (up to 32 KiB)" => errorTaskInstructions,
    "Capsule changed. Review its new version first." => errorCapsuleChanged,
    "Task changed. Refresh and try again." => errorTaskChanged,
    "Duplicate this task to change its scope" => errorTaskDuplicate,
    "Stop the current run first" => errorStopFirst,
    "Scheduled tasks are disabled" => errorTaskDisabled,
    "Invalid task state" => errorTaskState,
    "invalid base URL" => errorProviderUrl,
    "use an HTTP(S) URL without credentials, query or fragment" => errorProviderUrlFormat,
    "invalid header name" => errorHeaderName,
    "reserved, duplicate or invalid header" => errorHeader,
    "invalid API key" => errorApiKey,
    "replace credentials when changing provider or endpoint" => errorEndpoint,
    "Choose a valid model ID." => errorModelId,
    "This provider was removed. Choose another model and resend." => errorRemovedProvider,
    "Invalid context window" => errorContextWindow,
    "Not enough new history to compact." => errorCompactHistory,
    "Latest message exceeds the available context. Shorten it or select a larger model." => errorLongMessage,
    "Not enough space for messages. Check context window, project instructions and tools." =>
      errorContextSpace,
    "Previous run still active" => errorTaskPrevious,
    "Missed execution window" => errorTaskMissed,
    "/goal <objective> — start a goal\n/goal pause | resume | clear — manage the goal\n/compact [focus] — summarize older messages\n/resume — Continue an interrupted chat from saved results\n/help — list commands\n// — send a literal slash" =>
      commandHelpMessage,
    'sign in required' => errorSignIn,
    'session expired; sign in again' => errorExpired,
    'wrong setup code; find it in the unum-core logs (docker compose logs core)' => setupBadCode,
    'this server is already set up' => errorConfigured,
    'this server is not set up yet' || 'not set up' || 'the server is not set up' => errorNotConfigured,
    'choose a model' => setupNoModel,
    'The model declined to respond for safety reasons. Review your request and the conversation context.' =>
      errorModelRefusal,
    'HTTP 429' ||
    'HTTP 429 Too Many Requests' ||
    '429 · Too many requests' ||
    '429 Too many requests' ||
    '429 Too Many Requests' ||
    'Too many requests' ||
    'LLM returned 429 Too Many Requests. Try again later.' => errorTooManyRequests,
    'the LLM server did not answer' => errorModelTimeout,
    'current password is wrong' || 'wrong password' => authCurrentPasswordWrong,
    'invalid display name' => accountInvalidName,
    'invalid email' => authInvalidEmail,
    'email already in use' => accountDuplicateEmail,
    'invalid or expired reset code' => authInvalidReset,
    'password must be at least 8 characters' => setupShort,
    'session not found' => errorSession,
    'unexpected answer' => errorResponse,
    'no such project' || 'This project no longer exists.' => errorProject,
    'no such conversation' || 'This conversation no longer exists.' => errorConversation,
    'Could not load permissions.' => policyCouldNotLoadPermissions,
    "This conversation's project was deleted." => errorConversationProject,
    'No conversation is open.' => errorNoConversation,
    'no such skill' => errorSkill,
    'no such server' => errorServer,
    'browser request ended' => errorBrowserEnded,
    'a reply is still in progress' => errorInProgress,
    _ => message,
  };
}

class LocaleController extends ValueNotifier<Locale?> {
  LocaleController(SharedPreferences prefs) : _prefs = prefs, super(_resolve(prefs.getString(_key)));
  LocaleController.preview(super.value) : _prefs = null;
  final SharedPreferences? _prefs;
  static const _key = 'appearance.locale';

  static Locale? _resolve(String? tag) =>
      AppLocalizations.supportedLocales.where((locale) => locale.toLanguageTag() == tag).firstOrNull;

  Future<void> select(String tag) async {
    value = _resolve(tag);
    if (value == null) {
      await _prefs?.remove(_key);
    } else {
      await _prefs?.setString(_key, tag);
    }
  }
}

class LocaleScope extends InheritedNotifier<LocaleController> {
  const LocaleScope({required super.notifier, required super.child, super.key});
}

class LanguagePicker extends StatelessWidget {
  const LanguagePicker({this.compact = false, super.key});
  final bool compact;

  static const names = {'en': 'English', 'ja': '日本語', 'ko': '한국어'};

  @override
  Widget build(BuildContext context) => choice(context, compact: compact) ?? const SizedBox.shrink();
  static Widget? choice(BuildContext context, {bool compact = false}) {
    final controller = context.dependOnInheritedWidgetOfExactType<LocaleScope>()?.notifier;
    if (controller == null) return null;
    const supported = AppLocalizations.supportedLocales;
    final system = basicLocaleListResolution(WidgetsBinding.instance.platformDispatcher.locales, supported);
    return TRSelect<String>.controlled(
      inlineValue: !compact,
      presentation: TRSelectPresentation.adaptive(context),
      label: compact ? null : context.l10n.settingsLanguage,
      width: double.infinity,
      value: controller.value?.toLanguageTag() ?? 'system',
      items: [
        TRSelectItem(
          value: 'system',
          label: compact
              ? context.l10n.authSystemLanguage
              : context.l10n.settingsSystem(names[system.toLanguageTag()]!),
        ),
        for (final locale in supported)
          TRSelectItem(value: locale.toLanguageTag(), label: names[locale.toLanguageTag()]!),
      ],
      onValueChange: (tag) {
        if (tag != null) controller.select(tag);
      },
    );
  }
}
