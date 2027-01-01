import 'dart:async';

import 'package:go_router/go_router.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../core_client.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../pages/settings_page.dart';
import '../router.dart';
import '../settings_framework.dart';

class ConnectSettings extends StatefulWidget {
  const ConnectSettings({super.key, required this.api, this.leading});
  final CoreApi api;
  final Widget? leading;
  @override
  State<ConnectSettings> createState() => _ConnectSettingsState();
}

class _ConnectSettingsState extends State<ConnectSettings> {
  ConnectServiceSettings? service;
  Timer? refresh;
  bool busy = false, failed = false, uncertain = false;
  bool denied = false, legacy = false;
  bool get direct => widget.api.config.connectClient == null;

  @override
  void dispose() {
    refresh?.cancel();
    super.dispose();
  }

  @override
  void initState() {
    super.initState();
    if (direct) load();
  }

  Future<void> run(Future<void> Function() action) async {
    if (busy || !direct) return;
    refresh?.cancel();
    setState(() {
      uncertain = failed = false;
      busy = true;
    });
    try {
      await action();
    } catch (_) {
      failed = true;
      service = null;
    } finally {
      if (mounted) {
        setState(() => busy = false);
        if (!legacy && !uncertain && service?.state == ConnectServiceState.starting) {
          refresh = Timer(const Duration(seconds: 3), load);
        }
      }
    }
  }

  void load() => run(read);

  Future<void> read() async {
    final me = await widget.api.me();
    if (!mounted) return;
    denied = me.status != AccountStatus.active || me.role != AccountRole.admin;
    if (denied) {
      service = null;
      return;
    }
    try {
      service = await widget.api.connectSettings();
      legacy = service!.legacy;
    } on ApiException catch (e) {
      if (e.status != 404 && e.status != 405) rethrow;
      legacy = true;
      service = null;
    }
  }

  Future<void> change(ConnectServiceSettings reviewed, {required bool notifications}) async {
    if (reviewed != service || !reviewed.editable) return;
    final l = context.l10n;
    final title = notifications ? l.connectAdminMobile : l.connectAdminRemote;
    final enabled = notifications ? reviewed.mobile : reviewed.remote;
    final confirmed = enabled
        ? await confirmSettingsDanger(
            context,
            title: title,
            action: l.connectAdminStop,
            description: notifications ? l.connectAdminMobileStop : l.connectAdminRemoteStop,
          )
        : await showTREditor<bool>(
            context: context,
            builder: (dialog) => TREditor(
              title: Text(title),
              cancelLabel: l.commonCancel,
              content: TRFlowColumn.fields(
                children: [
                  Text(notifications ? l.connectAdminMobileConsent : l.connectAdminRemoteConsent),
                  Text(reviewed.origin!, textDirection: TextDirection.ltr),
                ],
              ),
              primaryAction: TRButton(
                intent: AppAction.commit,
                onPressed: () {
                  if (ModalRoute.isCurrentOf(dialog) == true) Navigator.pop(dialog, true);
                },
                child: Text(l.connectAgree),
              ),
            ),
          );
    if (confirmed != true || !mounted || ModalRoute.isCurrentOf(context) == false || reviewed != service) {
      return;
    }
    try {
      service = await widget.api.changeConnectSettings(
        reviewed,
        remote: notifications ? reviewed.remote : !reviewed.remote,
        mobile: notifications ? !reviewed.mobile : reviewed.mobile,
      );
    } catch (_) {
      uncertain = true;
      if (mounted) await read();
    }
  }

  Future<void> editProvider(ConnectServiceSettings reviewed) async {
    if (reviewed != service || !reviewed.canChangeOrigin || uncertain) return;
    await context.push<void>(Routes.child(context, 'origin'), extra: reviewed);
    // A discarded draft may follow a lost response. Never reuse stale consent.
    if (mounted) await read();
  }

  Widget options(AppLocalizations l, ConnectServiceSettings value) {
    final status = switch (value.state) {
      ConnectServiceState.unavailable => l.connectUnavailable,
      ConnectServiceState.disabled => l.connectDisabled,
      ConnectServiceState.starting => l.connectStarting,
      ConnectServiceState.active => l.connectActive,
      ConnectServiceState.failed => l.connectFailed,
      ConnectServiceState.managed => l.connectManaged,
    };
    final disabled = busy || uncertain || !value.editable;
    return TRSettingsGroup(
      children: [
        TRNavigationRow.staticContent(
          label: Text(l.connectAdminRemote),
          description: Text(l.connectAdminRemoteHelp),
          trailing: TRSwitch(
            checked: value.remote,
            disabled: disabled || (value.mobile && !value.pushSupported),
            semanticLabel: l.connectAdminRemote,
            onCheckedChange: (_) => run(() => change(value, notifications: false)),
          ),
        ),
        TRNavigationRow.staticContent(
          label: Text(l.connectAdminMobile),
          description: Text(value.pushSupported ? l.connectAdminMobileHelp : l.connectUnavailable),
          trailing: TRSwitch(
            checked: value.mobile,
            disabled: disabled || (!value.pushSupported && !value.mobile),
            semanticLabel: l.connectAdminMobile,
            onCheckedChange: (_) => run(() => change(value, notifications: true)),
          ),
        ),
        if (value.canChangeOrigin)
          TRNavigationRow(
            label: Text(l.connectProvider),
            description: Text(value.origin!, textDirection: TextDirection.ltr),
            trailing: Text(value.official ? l.connectOfficial : l.connectCustom),
            onPressed: disabled ? null : () => run(() => editProvider(value)),
          ),
        TRDisclosureRow(
          label: Text(l.linkLearn),
          description: Text(l.connectAdminInfo),
          summary: switch (value.state) {
            ConnectServiceState.active || ConnectServiceState.disabled => null,
            _ => Text(status),
          },
          content: TRDividedRows(
            children: [
              TRNavigationRow.staticContent(
                label: Text(status),
                description: value.canChangeOrigin || value.origin == null
                    ? null
                    : Text(value.origin!, textDirection: TextDirection.ltr),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return SettingsPage(
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.connect),
      pattern: const Preferences(),
      error: uncertain
          ? l.connectUncertain
          : failed
          ? l.connectFailure
          : null,
      retry: load,
      children: [
        if (!direct)
          SettingsEmptyState(l.connectDirect)
        else if (denied)
          SettingsEmptyState(l.viewerDenied)
        else if (legacy)
          SettingsEmptyState(l.connectAdminUpgrade)
        else if (service case final value?)
          options(l, value)
        else if (busy)
          const LoadingRegion(
            child: TRSettingsGroup(
              children: [
                TRNavigationRow.staticContent(
                  label: LoadingLine(.35),
                  description: LoadingLine(.75),
                  trailing: loadingSwitch,
                ),
                TRNavigationRow.staticContent(
                  label: LoadingLine(.35),
                  description: LoadingLine(.75),
                  trailing: loadingSwitch,
                ),
                TRNavigationRow.staticContent(label: LoadingLine(.35), description: LoadingLine(.75)),
                TRDisclosureRow.placeholder(label: LoadingLine(.3), description: LoadingLine(.75)),
              ],
            ),
          ),
      ],
    );
  }
}
