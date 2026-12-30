import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../command_lane.dart';
import '../l10n/localization.dart';
import '../live_resources.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import 'settings_page.dart' show SettingsCategory;

class DataSettings extends StatefulWidget {
  const DataSettings({required this.session, required this.category, this.leading, super.key})
    : assert(category == SettingsCategory.files || category == SettingsCategory.archive);
  final SettingsCategory category;
  final AppSession session;
  final Widget? leading;

  @override
  State<DataSettings> createState() => _DataSettingsState();
}

class _DataSettingsState extends State<DataSettings> with CommandLane, SettingsAsyncAction, LiveResources {
  @override
  AppSession get actionSession => widget.session;
  int? retention;
  bool get files => widget.category == SettingsCategory.files;

  @override
  void initState() {
    super.initState();
    watchResources(widget.session, {if (files) 'files' else 'settings'}, () async {
      if (busy) throw const RetryResource();
      await runRead(_read);
      if (error != null) throw const RetryResource();
    });
    runRead(_read);
  }

  Future<void> _read() async {
    final api = widget.session.api;
    retention = files ? (await api.filePage(summary: true)).days : (await api.archiveList()).days;
  }

  Future<void> changeFiles(int? days) async {
    if (days == null || retention == null || days == retention) return;
    final l = context.l10n;
    if (days != 0 &&
        !await confirmSettingsDanger(
          context,
          title: l.filesRetention,
          description: l.filesRetentionWarning,
          action: l.commonApply,
        )) {
      return;
    }
    if (mounted) await runThenRead(() => widget.session.api.setRetention(days), _read);
  }

  Future<void> changeArchive(int? days) async {
    if (retention == null || days == null || days == retention) return;
    final l = context.l10n;
    var count = 0;
    if (days > 0) {
      int? preview;
      await run(() async {
        preview = await widget.session.api.archiveCount(days: days);
      });
      if (!mounted || preview == null) return;
      count = preview!;
      if (!await confirmSettingsDanger(
        context,
        title: l.archiveRetention,
        description: l.archiveRetentionWarning(retentionPeriod(l, days), count),
        action: l.commonApply,
      )) {
        return;
      }
    }
    if (mounted) await runThenRead(() => widget.session.api.setArchiveDays(days, count), _read);
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SettingsPage(
      pattern: const Preferences(),
      leading: widget.leading,
      heading: SettingsHeading.category(widget.category),
      error: error,
      retry: retryRead,
      children: [
        TRSettingsForm(
          key: SettingsTarget.anchor(context, 'retention'),
          children: [
            retentionChoice(
              context,
              label: files ? l.filesRetention : l.archiveRetention,
              days: retention,
              loading: retention == null && busy,
              enabled: retention != null && !busy && retryRead == null,
              onChanged: files ? changeFiles : changeArchive,
            ),
            if (!files)
              TRNavigationRow(
                label: Text(l.manageArchive),
                onPressed: () => context.go(Routes.viewer(SettingsCategory.archive)),
              ),
          ],
        ),
        if ((retention ?? 0) > 0) AppText.support(files ? l.filesExpiryHint : l.archiveExpiryHint),
      ],
    );
  }
}
