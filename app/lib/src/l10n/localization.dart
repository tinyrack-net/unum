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
    'all' => statusAll,
    'active' => statusActive,
    'queued' => statusQueued,
    'running' => chatRunning,
    'waiting_for_approval' => statusWaiting,
    'blocked' => statusBlocked,
    'completed' => appsCompleted,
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
    'sign in required' => errorSignIn,
    'session expired; sign in again' => errorExpired,
    'wrong setup code; find it in the agent-core logs (docker compose logs core)' => setupBadCode,
    'this server is already set up' => errorConfigured,
    'this server is not set up yet' || 'not set up' || 'the server is not set up' => errorNotConfigured,
    'choose a model' => setupNoModel,
    'the LLM server did not answer' => errorModelTimeout,
    'current password is wrong' || 'wrong password' => authWrongPassword,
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
    _ when message.startsWith('could not list models: ') => errorModelDetails(
      message.substring('could not list models: '.length),
    ),
    _ => message,
  };
}

class LocaleController extends ValueNotifier<Locale?> {
  LocaleController(this._prefs) : super(_resolve(_prefs.getString(_key)));
  final SharedPreferences _prefs;
  static const _key = 'appearance.locale';

  static Locale? _resolve(String? tag) =>
      AppLocalizations.supportedLocales.where((locale) => locale.toLanguageTag() == tag).firstOrNull;

  Future<void> select(String tag) async {
    value = _resolve(tag);
    if (value == null) {
      await _prefs.remove(_key);
    } else {
      await _prefs.setString(_key, tag);
    }
  }
}

class LocaleScope extends InheritedNotifier<LocaleController> {
  const LocaleScope({required super.notifier, required super.child, super.key});
}

class LanguagePicker extends StatelessWidget {
  const LanguagePicker({super.key});

  static const names = {'en': 'English', 'ja': '日本語', 'ko': '한국어'};

  @override
  Widget build(BuildContext context) {
    final controller = context.dependOnInheritedWidgetOfExactType<LocaleScope>()?.notifier;
    if (controller == null) return const SizedBox.shrink();
    const supported = AppLocalizations.supportedLocales;
    final system = basicLocaleListResolution(WidgetsBinding.instance.platformDispatcher.locales, supported);
    return TRSelect<String>.controlled(
      label: context.l10n.settingsLanguage,
      width: double.infinity,
      value: controller.value?.toLanguageTag() ?? 'system',
      items: [
        TRSelectItem(value: 'system', label: context.l10n.settingsSystem(names[system.toLanguageTag()]!)),
        for (final locale in supported)
          TRSelectItem(value: locale.toLanguageTag(), label: names[locale.toLanguageTag()]!),
      ],
      onValueChange: (tag) {
        if (tag != null) controller.select(tag);
      },
    );
  }
}
