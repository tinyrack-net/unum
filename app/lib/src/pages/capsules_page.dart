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

class CapsulesSettings extends StatefulWidget {
  const CapsulesSettings({required this.session, this.leading, this.name, super.key});
  final String? name;
  final AppSession session;
  final Widget? leading;
  @override
  State<CapsulesSettings> createState() => _CapsulesState();
}

class _CapsulesState extends State<CapsulesSettings> with ReloadOnReturn {
  @override
  void reload() => load(name: widget.name);
  CoreApi get api => widget.session.api;
  List<String>? names;
  String? opening, source;
  Map<String, dynamic>? selected;
  String? error;
  bool busy = false;
  @override
  void initState() {
    super.initState();
    names = widget.session.queries.peek(Queries.capsules);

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
        final action = reset ? context.l10n.capsulesResetData : context.l10n.capsulesUninstall;
        final ok = await showTRAlertDialog<bool>(
          context: context,
          builder: (c) => TRAlertDialog(
            title: Text(context.l10n.capsulesConfirmAction(action.toString(), name.toString())),
            description: Text(
              reset ? context.l10n.capsulesResetWarning : context.l10n.capsulesTheCodeTestsAndPrivateDataWill,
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
          await api.resetCapsule(name);
        } else {
          await api.uninstallCapsule(name);
          if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
          return;
        }
      }
      final capsules = name == null ? await widget.session.queries.fetch(Queries.capsules) : null;
      final details = name == null ? null : await api.capsuleInfo(name);
      if (mounted) {
        setState(() {
          names = capsules;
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
    final files = (selected?['files'] as Map?)?.cast<String, String>() ?? {};
    final manifest = selected?['manifest'];
    final tools = manifest is Map ? manifest['tools'] : null;
    final path = files.containsKey(source) ? source : files.keys.firstOrNull;
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(context.l10n.settingsCapsules),
        contentMaxWidth: pageMaxWidth,
        paneActions: [
          TRPaneAction(
            iconOnly: true,
            label: context.l10n.capsulesRefresh,
            icon: LucideIcons.refreshCw,
            onPressed: busy ? null : reload,
          ),
        ],
      ),
      children: [
        if (error != null) ErrorAlert(error!),

        if (widget.name == null)
          Section(
            title: context.l10n.capsulesInstalled,
            description: context.l10n.capsulesIntroduction,
            child: TRNavigationGroup(
              children: [
                if (names == null && busy)
                  const LoadingRegion(
                    child: LoadingRows(
                      leading: Icon(LucideIcons.blocks),
                      trailing: Icon(LucideIcons.chevronRight),
                    ),
                  ),
                if (names?.isEmpty ?? false) Text(context.l10n.capsulesEmpty),
                for (final capsule in names ?? const <String>[])
                  TRNavigationRow(
                    label: Text(capsule),
                    leading: const Icon(LucideIcons.blocks),
                    onPressed: () => context.go(Routes.detail(SettingsCategory.capsules, capsule)),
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
                      for (final action in [context.l10n.capsulesResetData, context.l10n.capsulesUninstall])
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
        ] else if (name != null) ...[
          Section(
            title: name,
            description: context.l10n.capsulesPrivateStorage(selected!['stored_keys'].toString()),
            child: Wrap(
              spacing: TRSpacing.medium,
              runSpacing: TRSpacing.small,
              children: [
                for (final (reset, action) in [
                  (true, context.l10n.capsulesResetData),
                  (false, context.l10n.capsulesUninstall),
                ])
                  TRButton(
                    appearance: TRAppearance.outline,
                    onPressed: busy ? null : () => load(name: name, reset: reset),
                    child: Text(action),
                  ),
              ],
            ),
          ),
          if (script == null) ...[
            if (tools is! Map || tools.isEmpty)
              Section(
                title: context.l10n.capsuleTools,
                child: Text(tools is Map ? context.l10n.mcpToolCount('0') : context.l10n.capsuleInvalid),
              )
            else
              Section.list(
                title: context.l10n.capsuleTools,
                children: [
                  for (final entry in tools.entries)
                    TRCollapsible(
                      trigger: Text(entry.key.toString()),
                      content: TRText.selectable(const JsonEncoder.withIndent('  ').convert(entry.value)),
                    ),
                ],
              ),
            if (path != null)
              Section(
                title: context.l10n.settingsFiles,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  spacing: TRSpacing.medium,
                  children: [
                    TRSelect<String>.controlled(
                      presentation: TRSelectPresentation.adaptive(context),
                      value: path,
                      items: [for (final p in files.keys) TRSelectItem(value: p, label: p)],
                      onValueChange: (v) => setState(() => source = v),
                    ),
                    TRText.selectable(files[path]!),
                  ],
                ),
              ),
          ] else ...[
            Section(
              title: context.l10n.capsulesRequestedAccess,
              child: TRText.selectable(
                const JsonEncoder.withIndent('  ').convert({
                  for (final k in ['read', 'write', 'fetch']) k: script[k],
                  if (script['calls'] != null) 'calls': script['calls'],
                }),
              ),
            ),
            Section(title: 'JavaScript', child: TRText.selectable(script['code'] as String)),
            Section(
              title: context.l10n.capsulesTests,
              child: TRText.selectable(
                script['tests'] == '' ? context.l10n.capsulesNoTestsSaved : script['tests'] as String,
              ),
            ),
          ],
        ],
      ],
    );
  }
}
