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

  Future<void> load({String? name, String? action}) async {
    if (busy) return;
    setState(() {
      busy = true;
      error = null;
    });
    try {
      if (action != null && name != null) {
        final ok = await showTRAlertDialog<bool>(
          context: context,
          builder: (c) => TRAlertDialog(
            title: Text('$action: $name?'),
            description: Text(
              action == 'Reset data'
                  ? 'This permanently clears the app’s private data and run history. Shared files are kept.'
                  : 'The code, tests and private data will be deleted. Shared files are kept.',
            ),
            actions: [
              TRButton(
                appearance: TRAppearance.ghost,
                onPressed: () => Navigator.pop(c, false),
                child: const Text('Cancel'),
              ),
              TRButton(intent: TRIntent.danger, onPressed: () => Navigator.pop(c, true), child: Text(action)),
            ],
          ),
        );
        if (ok != true) return;
        if (action == 'Reset data') {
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
        title: const Text('Mini-apps'),
        contentMaxWidth: pageMaxWidth,
        actions: [
          TRIconButton(
            label: 'Refresh apps',
            icon: const Icon(LucideIcons.refreshCw),
            onPressed: busy ? null : () => load(name: name),
          ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),
        if (busy) const Center(child: TRSpinner()),
        Section(
          title: 'Installed apps',
          description: 'Ask the assistant to create and test a TypeScript mini-app. Live runs follow your permission settings.',
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (!busy && names.isEmpty) const Text('No mini-apps installed.'),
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
            description: 'Private storage: ${selected!['stored_keys']} keys',
            child: Wrap(
              spacing: TRSpacing.medium,
              runSpacing: TRSpacing.small,
              children: [
                for (final action in ['Reset data', 'Uninstall'])
                  TRButton(
                    appearance: TRAppearance.outline,
                    onPressed: busy ? null : () => load(name: name, action: action),
                    child: Text(action),
                  ),
              ],
            ),
          ),
          if (script['browser'] != null)
            Section(
              title: 'Browser runs',
              description:
                  'Last 10 live executions. Inputs, page content and credentials are not saved here.',
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (runs.isEmpty) const Text('No runs yet.'),
                  for (final run in runs) _BrowserRun(run),
                ],
              ),
            ),
          Section(
            title: 'Requested access',
            child: SelectableText(
              const JsonEncoder.withIndent('  ').convert({
                for (final k in ['read', 'write', 'fetch', 'browser']) k: script[k],
              }),
            ),
          ),
          Section(title: 'TypeScript', child: SelectableText(script['code'] as String)),
          Section(
            title: 'Tests',
            child: SelectableText(script['tests'] == '' ? 'No tests saved.' : script['tests'] as String),
          ),
        ],
      ],
    );
  }
}

class _BrowserRun extends StatelessWidget {
  const _BrowserRun(this.run);
  final Map<String, dynamic> run;
  @override
  Widget build(BuildContext context) {
    final time = DateTime.fromMillisecondsSinceEpoch((run['time'] as int) * 1000)
        .toLocal()
        .toString()
        .split('.')
        .first;
    final steps = (run['steps'] as List).cast<Map<String, dynamic>>();
    final state = run['ok'] == true ? 'Completed' : 'Failed';
    return TRCollapsible(
      key: ValueKey(run),
      trigger: Text('$state · $time · ${run['ms']} ms'),
      content: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('${steps.length} steps · ${run['recorded'] == true ? 'Recording requested' : 'Live only'}'),
          for (final (index, step) in steps.indexed)
            SelectableText(
              '${index + 1}. Tab ${(step['tab'] as int) + 1} · ${step['op']} · ${step['ms']} ms · ${step['ok'] == true ? 'OK' : 'Failed'}',
            ),
        ],
      ),
    );
  }
}
