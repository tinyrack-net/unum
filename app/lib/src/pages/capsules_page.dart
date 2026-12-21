import '../live_resources.dart';
import '../queries.dart';
import '../settings_framework.dart';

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

class _CapsulesState extends State<CapsulesSettings> with LiveResources, ReloadOnReturn, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  @override
  void reload() => load(name: widget.name);
  CoreApi get api => widget.session.api;
  List<String>? names;
  Query<Map<String, dynamic>> _details(String name) =>
      widget.session.queries.key(('capsules', name), (api) => api.capsuleInfo(name));
  String? opening;
  Map<String, dynamic>? selected;

  @override
  void initState() {
    super.initState();
    if (widget.name case final name?) {
      selected = widget.session.queries.peek(_details(name));
    } else {
      names = widget.session.queries.peek(Queries.capsules);
    }

    reload();
    watchResources(widget.session, {'capsules'}, () async {
      if (busy || _editing) throw const RetryResource();
      final revision = _revision;
      final name = widget.name;
      try {
        await _read(name, revision: revision);
      } on ApiException catch (e) {
        if (mounted && !busy && !_editing && revision == _revision && error == null) {
          setState(() => error = e.message);
        }
        rethrow;
      }
    });
  }

  int _revision = 0;
  bool _editing = false, _mutationFailed = false;
  @override
  void settled() {
    _revision++;
    opening = null;
  }

  Future<void> load({String? name, bool? reset}) => run(() async {
    if (name != selected?['name']) opening = name;
    _mutationFailed = reset != null;
    if (reset != null && name != null) {
      if (reset) {
        await api.resetCapsule(name);
      } else {
        await api.uninstallCapsule(name);
        if (mounted && ModalRoute.of(context)!.isCurrent) context.pop();
        return;
      }
    }
    _mutationFailed = false;
    await _read(name);
  });

  Future<void> _read(String? name, {int? revision}) async {
    final queries = widget.session.queries;
    Future<T> read<T>(Query<T> key) => revision == null ? queries.fetch(key) : queries.fresh(key);
    final capsules = name == null ? await read(Queries.capsules) : null;
    final details = name == null ? null : await read(_details(name));
    if (!mounted) return;
    if (revision != null && (busy || _editing || revision != _revision || widget.name != name)) {
      throw const RetryResource();
    }
    setState(() {
      names = capsules;
      selected = details;
      if (!_mutationFailed) error = null;
    });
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
    _editing = true;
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
      _editing = false;
      draft.dispose();
    }
    if (mounted && saved) await load(name: name);
  }

  @override
  Widget build(BuildContext context) {
    final data = selected;
    final name = data?['name'] as String?;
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
    return SettingsPage(
      pattern: widget.name == null ? const Collection() : const Detail(),
      leading: widget.leading,
      heading: widget.name == null
          ? const SettingsHeading.category(SettingsCategory.capsules)
          : SettingsHeading.secondary(widget.name!),
      error: error,
      retry: reload,
      children: [
        if (widget.name == null) ...[
          ...settingsCollection(
            items: names,
            error: error,
            skeleton: const LoadingRows(
              settings: true,
              leading: Icon(LucideIcons.blocks),
              trailing: Icon(LucideIcons.chevronRight),
            ),
            empty: SettingsEmptyState(l.capsulesEmpty, description: l.capsulesCreateHint),
            content: (capsules) => [
              TRSettingsGroup(
                children: [
                  for (final capsule in capsules)
                    TRNavigationRow(
                      label: Text(capsule),
                      leading: const Icon(LucideIcons.blocks),
                      onPressed: () => context.go(Routes.detail(SettingsCategory.capsules, capsule)),
                    ),
                ],
              ),
            ],
          ),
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
            description: l.capsulesPermissionsHint,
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
            child: const LoadingRegion(child: LoadingRows(settings: true, widths: [.4, .5])),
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
              description: l.capsulesPermissionsHint,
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
                  onPressed: busy ? null : () => _sources(data!, sources, script != null),
                ),
              ],
            ),
          Section(
            title: l.sourceData,
            description: l.capsulesPrivateStorage(selected!['stored_keys'].toString()),
            child: SettingsDangerZone(
              busy: busy,
              actions: [
                for (final (reset, action) in [(true, l.capsulesResetData), (false, l.capsulesUninstall)])
                  (
                    label: action,
                    title: l.capsulesConfirmAction(action, name),
                    description: reset ? l.capsulesResetWarning : l.capsulesTheCodeTestsAndPrivateDataWill,
                    confirmed: () => load(name: name, reset: reset),
                  ),
              ],
            ),
          ),
        ],
      ],
    );
  }
}
