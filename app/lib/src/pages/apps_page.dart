import 'package:intl/intl.dart';
import 'package:agent_app/src/l10n/localization.dart';

import 'dart:convert';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../widgets.dart';

class AppsSettings extends StatefulWidget {
  const AppsSettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<AppsSettings> createState() => _AppsState();
}

class _AppsState extends State<AppsSettings> {
  CoreApi get api => widget.session.api;
  List<String> names = [];
  Map<String, dynamic>? selected;
  String? error;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    load();
  }

  Future<void> load({String? name, bool? reset}) async {
    if (busy) return;
    setState(() {
      busy = true;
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
          name = null;
        }
      }
      final apps = await api.apps();
      final details = name != null && apps.contains(name) ? await api.appInfo(name) : null;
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
      if (mounted) setState(() => busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final name = selected?['name'] as String?;
    final runs = (selected?['runs'] as List? ?? const []).cast<Map<String, dynamic>>();
    final script = selected?['script'] as Map<String, dynamic>?;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.settingsApps),
        contentMaxWidth: pageMaxWidth,
        actions: [
          TRIconButton(
            label: context.l10n.appsRefreshApps,
            icon: const Icon(LucideIcons.refreshCw),
            onPressed: busy ? null : () => load(name: name),
          ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (busy) const Center(child: TRSpinner()),
        Section(
          title: context.l10n.appsInstalledApps,
          description: context.l10n.appsAskTheAssistantToCreateAndTest,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!busy && names.isEmpty) Text(context.l10n.appsNoMiniAppsInstalled),
              for (final app in names)
                TRNavigationRow(
                  label: Text(app),
                  leading: const Icon(LucideIcons.blocks),
                  onPressed: () => load(name: app),
                ),
            ],
          ),
        ),
        if (script != null && name != null) ...[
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
          if (script['browser'] != null)
            Section(
              title: context.l10n.appsRuns,
              description: context.l10n.appsHistoryHint,
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (runs.isEmpty) Text(context.l10n.appsNoRuns),
                  for (final run in runs) _BrowserRun(run),
                ],
              ),
            ),
          Section(
            title: context.l10n.appsRequestedAccess,
            child: SelectableText(
              const JsonEncoder.withIndent('  ').convert({
                for (final k in ['read', 'write', 'fetch', 'browser']) k: script[k],
              }),
            ),
          ),
          Section(title: 'TypeScript', child: SelectableText(script['code'] as String)),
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

class _BrowserRun extends StatelessWidget {
  const _BrowserRun(this.run);
  String _operation(AppLocalizations l, String op) => switch (op) {
    'open' => l.operationOpen,
    'goto' => l.operationGoto,
    'help' => l.operationHelp,
    'login' => l.authSignIn,
    'verify' => l.requestVerify,
    'submit' => l.operationSubmit,
    'upload' => l.filesUpload,
    'download' => l.operationDownload,
    'reload' => l.operationReload,
    'back' => l.operationBack,
    'snapshot' => l.operationSnapshot,
    'screenshot' => l.operationScreenshot,
    'read' => l.operationRead,
    'extract' => l.operationExtract,
    'exists' => l.operationExists,
    'wait' => l.operationWait,
    'wait_url' => l.operationWaitUrl,
    'click' => l.operationClick,
    'fill' => l.operationFill,
    'select' => l.operationSelect,
    'press' => l.operationPress,
    'scroll' => l.operationScroll,
    'close' => l.windowClose,
    _ => op,
  };
  final Map<String, dynamic> run;
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final time = DateFormat.yMd(l.localeName)
        .add_jms()
        .format(DateTime.fromMillisecondsSinceEpoch((run['time'] as int) * 1000));
    final steps = (run['steps'] as List).cast<Map<String, dynamic>>();
    final state = run['ok'] == true ? l.appsCompleted : l.chatFailed;
    return TRCollapsible(
      key: ValueKey(run),
      trigger: Text(l.appsRunHeader(state, time, run['ms'].toString())),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(l.appsRunSummary(steps.length, run['recorded'] == true ? l.appsRecorded : l.appsLive)),
          for (final (index, step) in steps.indexed)
            SelectableText(
              l.appsStep(
                (index + 1).toString(),
                ((step['tab'] as int) + 1).toString(),
                _operation(l, step['op'] as String),
                step['ms'].toString(),
                step['ok'] == true ? l.appsSuccess : l.chatFailed,
              ),
            ),
        ],
      ),
    );
  }
}
