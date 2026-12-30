import 'package:tinyrack_ui/tinyrack_ui.dart';

/// Visual policy only. The domain still decides availability, confirmation
/// and side effects. Keep actual Tinyrack controls visible to slot checkers.
abstract final class AppAction {
  static const swatch = TRIntent.neutral;
  static const commit = TRIntent.primary;
  static const destructive = TRIntent.danger;
  static const auxiliary = TRAppearance.ghost;
  static const alternative = TRAppearance.solid;
  static const submit = TRAppearance.solid;
  static const cancel = TRAppearance.ghost;
  static const retry = TRAppearance.solid;
  static const inlineRemoval = TRAppearance.ghost;
  static const editorRemoval = TRAppearance.ghost;

  static TRIntent queueRemoval({required bool highlighted}) => highlighted ? destructive : TRIntent.neutral;
  static TRIntent panel({required bool open, required bool warning}) => warning
      ? TRIntent.warning
      : open
      ? TRIntent.primary
      : TRIntent.neutral;
  static TRIntent approval({required bool destructive}) => destructive ? AppAction.destructive : commit;
  static TRIntent request({required bool destructive, required bool sensitive}) => destructive
      ? AppAction.destructive
      : sensitive
      ? TRIntent.warning
      : commit;
  static TRAppearance tool(bool active) => active ? TRAppearance.solid : auxiliary;
  static TRAppearance filter(bool active) => active ? TRAppearance.solid : auxiliary;

  /// The only outlined role: an unselected option beside a filled one.
  static ({TRIntent intent, TRAppearance appearance}) choice(bool selected, {bool navigation = false}) => (
    intent: selected ? TRIntent.primary : TRIntent.neutral,
    appearance: selected
        ? TRAppearance.solid
        : navigation
        ? TRAppearance.ghost
        : TRAppearance.outline,
  );
}
