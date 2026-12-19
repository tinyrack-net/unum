import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';

import 'dart:convert';

import 'package:go_router/go_router.dart';

import '../router.dart';
import 'settings_page.dart';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../loading.dart';
import '../widgets.dart';

class AppsSettings extends StatefulWidget {
  const AppsSettings({required this.session, this.leading, this.name, super.key});
  final String? name;
  final AppSession session;
  final Widget? leading;
  @override
  State<AppsSettings> createState() => _AppsState();
}

class _AppsState extends State<AppsSettings> with ReloadOnReturn {
  @override
  void reload() => load(name: widget.name);
  CoreApi get api => widget.session.api;
  List<String>? names;
  String? opening;
  Map<String, dynamic>? selected;
  String? error;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    names = widget.session.queries.peek(Queries.apps);

    reload();
  }

  Future<void> load({String? name, bool? reset}) async {
    if (busy) return;
    setState(() {
      busy = true;
      if (name != selected?['name']) opening = name;
      error = null;
    });
    try {
      if (reset != null && name != null) {
        final action = reset ? context.l10n.appsResetData : context.l10n.appsUninstall;
        final ok = await showTRAlertDialog<bool>(
          context: context,
          builder: (c) => TRAlertDialog(
            title: Text(context.l10n.appsConfirmAction(action.toString(), name.toString())),
            description: Text(
              reset
                  ? context.l10n.appsThisPermanentlyClearsTheAppSPrivate
                  : context.l10n.appsTheCodeTestsAndPrivateDataWill,
            ),
            actions: [
              TRButton(
                appearance: TRAppearance.ghost,
                onPressed: () => Navigator.pop(c, false),
                child: Text(context.l10n.commonCancel),
              ),
              TRButton(intent: TRIntent.danger, onPressed: () => Navigator.pop(c, true), child: Text(action)),
            ],
          ),
        );
        if (ok != true) return;
        if (reset) {
          await api.resetApp(name);
        } else {
          await api.uninstallApp(name);
          if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
          return;
        }
      }
      final apps = name == null ? await widget.session.queries.fetch(Queries.apps) : null;
      final details = name == null ? null : await api.appInfo(name);
      if (mounted) {
        setState(() {
          names = apps;
          selected = details;
        });
      }
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
      } else if (mounted) {
        setState(() => error = e.message);
      }
    } catch (e) {
      if (mounted) setState(() => error = e.toString());
    } finally {
      if (mounted) {
        setState(() {
          busy = false;
          opening = null;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = selected?['name'] as String?;
    final script = selected?['script'] as Map<String, dynamic>?;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.settingsApps),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          TRPaneAction(
            iconOnly: true,
            label: context.l10n.appsRefreshApps,
            icon: LucideIcons.refreshCw,
            onPressed: busy ? null : reload,
          ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),

        if (widget.name == null)
          Section(
            title: context.l10n.appsInstalledApps,
            description: context.l10n.appsAskTheAssistantToCreateAndTest,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (names == null && busy)
                  const LoadingRegion(
                    child: LoadingRows(
                      leading: Icon(LucideIcons.blocks),
                      trailing: Icon(LucideIcons.chevronRight),
                    ),
                  ),
                if (names?.isEmpty ?? false) Text(context.l10n.appsNoMiniAppsInstalled),
                for (final app in names ?? const <String>[])
                  TRNavigationRow(
                    label: Text(app),
                    leading: const Icon(LucideIcons.blocks),
                    onPressed: () => context.go(Routes.detail(SettingsCategory.apps, app)),
                  ),
              ],
            ),
          ),
        if (opening case final pending?) ...[
          Section(
            title: pending,
            child: LoadingRegion(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                spacing: TRSpacing.medium,
                children: [
                  const LoadingLine(.4),
                  Wrap(
                    spacing: TRSpacing.medium,
                    runSpacing: TRSpacing.small,
                    children: [
                      for (final action in [context.l10n.appsResetData, context.l10n.appsUninstall])
                        LoadingSlot(TRButton(onPressed: null, child: Text(action))),
                    ],
                  ),
                ],
              ),
            ),
          ),
          const Section(
            title: 'JavaScript',
            child: LoadingRegion(
              child: Column(
                children: [LoadingLine(.5), LoadingLine(.75), LoadingLine(.62), LoadingLine(.32)],
              ),
            ),
          ),
        ] else if (script != null && name != null) ...[
          Section(
            title: name,
            description: context.l10n.appsPrivateStorage(selected!['stored_keys'].toString()),
            child: Wrap(
              spacing: TRSpacing.medium,
              runSpacing: TRSpacing.small,
              children: [
                for (final (reset, action) in [
                  (true, context.l10n.appsResetData),
                  (false, context.l10n.appsUninstall),
                ])
                  TRButton(
                    appearance: TRAppearance.outline,
                    onPressed: busy ? null : () => load(name: name, reset: reset),
                    child: Text(action),
                  ),
              ],
            ),
          ),
          Section(
            title: context.l10n.appsRequestedAccess,
            child: SelectableText(
              const JsonEncoder.withIndent('  ').convert({
                for (final k in ['read', 'write', 'fetch']) k: script[k],
              }),
            ),
          ),
          Section(title: 'JavaScript', child: SelectableText(script['code'] as String)),
          Section(
            title: context.l10n.appsTests,
            child: SelectableText(
              script['tests'] == '' ? context.l10n.appsNoTestsSaved : script['tests'] as String,
            ),
          ),
        ],
      ],
    );
  }
}
