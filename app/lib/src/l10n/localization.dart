import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import 'generated/app_localizations.dart';
export 'generated/app_localizations.dart';

// material_ui uses different delegate types from the SDK's legacy Material library.
const appDelegates = [AppLocalizations.delegate, ...GlobalMaterialLocalizations.delegates];

extension LocalizationContext on BuildContext {
  AppLocalizations get l10n => AppLocalizations.of(this);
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
