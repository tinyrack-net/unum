import '../queries.dart';

import 'package:unum_app/src/l10n/localization.dart';

import 'dart:convert';

import 'package:go_router/go_router.dart';

import '../router.dart';
import 'settings_page.dart';
import 'asset_documents.dart';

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
  String? opening;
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

  Future<void> _sources(Map<String, dynamic> data, Map<String, String> files, bool legacy) async {
    final name = data['name'] as String;
    final draft = AssetDocuments(
      files,
      selected: files.keys.where((p) => p.endsWith('.js')).firstOrNull ?? files.keys.first,
      fixed: legacy ? files.keys.toSet() : {'capsule.json'},
      locked: {'capsule.json'},
      allowFiles: !legacy,
    );
    var saved = false;
    try {
      await openAssetEditor(context, draft, name, () async {
        if (!draft.dirty) return;
        final sources = draft.files..remove('capsule.json');
        try {
          await api.saveCapsuleSources(name, data['revision'] as int, data['source_id'] as String, sources);
          saved = true;
        } on ApiException catch (e) {
          if (e.unauthorized) await widget.session.unauthorized();
          if (mounted && e.message.contains('capsule changed')) throw context.l10n.draftConflict;
          rethrow;
        }
      }, confirmExit: true);
    } finally {
      draft.dispose();
    }
    if (mounted && saved) await load(name: name);
  }

  @override
  Widget build(BuildContext context) {
    final name = selected?['name'] as String?;
    final script = selected?['script'] as Map<String, dynamic>?;
    final files = (selected?['files'] as Map?)?.cast<String, String>() ?? {};
    final manifest = selected?['manifest'];
    final tools = manifest is Map ? manifest['tools'] : null;
    final l = context.l10n;
    final sources = script == null
        ? files
        : {'index.js': script['code'] as String, 'tests.js': script['tests'] as String};
    final grants = <String>{};
    for (final def in [?script, if (tools is Map) ...tools.values.whereType<Map>()]) {
      for (final (key, label) in [
        ('read', l.sourceRead),
        ('write', l.sourceWrite),
        ('fetch', l.sourceNetwork),
        ('calls', l.capsuleTools),
      ]) {
        if (def[key] case final List values) {
          for (final value in values) {
            if (value is Map) {
              final methods = value['methods'];
              grants.add('$label · ${methods is List ? methods.join(', ') : 'GET'} ${value['url']}');
            } else {
              grants.add('$label · $value');
            }
          }
        }
      }
    }
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: Text(widget.name ?? context.l10n.settingsCapsules),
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

        if (widget.name == null) ...[
          if (names == null && busy)
            const LoadingRegion(
              child: LoadingRows(
                settings: true,
                leading: Icon(LucideIcons.blocks),
                trailing: Icon(LucideIcons.chevronRight),
              ),
            )
          else if (names?.isEmpty ?? false)
            TRSettingsGroup(
              children: [
                TRNavigationRow.staticContent(
                  label: Text(l.capsulesEmpty),
                  description: Text(l.capsulesIntroduction),
                ),
              ],
            )
          else if (names != null)
            TRSettingsGroup(
              children: [
                for (final capsule in names ?? const <String>[])
                  TRNavigationRow(
                    label: Text(capsule),
                    leading: const Icon(LucideIcons.blocks),
                    onPressed: () => context.go(Routes.detail(SettingsCategory.capsules, capsule)),
                  ),
              ],
            ),
          if (names?.isNotEmpty == true) TRText(l.capsulesIntroduction, color: TRTextColor.muted),
        ],
        if (opening != null) ...[
          Section.list(
            title: l.capsuleTools,
            children: [
              for (final width in [.6, .48])
                LoadingRegion(
                  child: TRCollapsible(
                    embedded: true,
                    disabled: true,
                    trigger: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      spacing: TRSpacing.extraSmall,
                      children: [
                        const LoadingLine(.24),
                        DefaultTextStyle.merge(
                          style: TRTypography.resolve(context, TRTextVariant.body),
                          child: LoadingLine(width),
                        ),
                      ],
                    ),
                    content: const SizedBox.shrink(),
                  ),
                ),
            ],
          ),
          Section(
            title: l.capsulesRequestedAccess,
            child: const LoadingRegion(child: TRSettingsForm(children: [LoadingLine(.4)])),
          ),
          const LoadingRegion(
            child: LoadingRows(
              settings: true,
              widths: [.4],
              description: true,
              leading: Icon(LucideIcons.folder),
              trailing: Icon(LucideIcons.chevronRight),
            ),
          ),
          Section(
            title: l.sourceData,
            description: l.capsulesPrivateStorage('…'),
            child: LoadingRegion(
              child: Wrap(
                spacing: TRSpacing.medium,
                runSpacing: TRSpacing.small,
                children: [
                  for (final action in [l.capsulesResetData, l.capsulesUninstall])
                    LoadingSlot(
                      TRButton(
                        intent: TRIntent.danger,
                        appearance: TRAppearance.ghost,
                        onPressed: null,
                        child: Text(action),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ] else if (name != null) ...[
          if (script == null)
            if (tools is! Map || tools.isEmpty)
              Section(
                title: l.capsuleTools,
                child: Text(tools is Map ? l.mcpToolCount('0') : l.capsuleInvalid),
              )
            else
              Section.list(
                title: l.capsuleTools,
                children: [
                  for (final e in tools.entries)
                    TRCollapsible(
                      embedded: true,
                      trigger: Column(
                        spacing: TRSpacing.extraSmall,
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(e.key.toString()),
                          if (e.value is Map &&
                              e.value['description'] is String &&
                              e.value['description'] != e.key)
                            TRText(e.value['description'] as String, color: TRTextColor.muted),
                        ],
                      ),
                      content: TRText.selectable(const JsonEncoder.withIndent('  ').convert(e.value)),
                    ),
                ],
              ),
          if (script != null || tools is Map)
            Section(
              title: l.capsulesRequestedAccess,
              child: TRSettingsForm(
                children: [
                  if (grants.isEmpty)
                    Text(l.mcpNone)
                  else
                    for (final grant in grants) TRText.selectable(grant),
                ],
              ),
            ),
          if (sources.isNotEmpty)
            TRSettingsGroup(
              children: [
                TRNavigationRow(
                  label: Text(l.sourceFiles),
                  description: Text(l.skillsFileCount(sources.length)),
                  leading: const Icon(LucideIcons.folder),
                  onPressed: busy ? null : () => _sources(selected!, sources, script != null),
                ),
              ],
            ),
          Section(
            title: l.sourceData,
            description: l.capsulesPrivateStorage(selected!['stored_keys'].toString()),
            child: TRSettingsGroup(
              children: [
                for (final (reset, action) in [(true, l.capsulesResetData), (false, l.capsulesUninstall)])
                  TRNavigationRow(
                    label: TRText(action, color: TRTextColor.danger),
                    disclosure: false,
                    onPressed: busy ? null : () => load(name: name, reset: reset),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
