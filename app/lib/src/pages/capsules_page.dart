import '../command_lane.dart';
import '../action_roles.dart';

import 'dart:async';
import 'dart:convert';

import 'package:file_selector/file_selector.dart';
import 'package:go_router/go_router.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' show parseFragment;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../chat/browser_viewer.dart';
import '../chat/capsule_source_review.dart';
import '../core_client.dart';
import '../demo/capsule_refresh.dart';
import '../demo/demo_session.dart' show DemoActions;
import '../editor.dart' show AppEditor;
import '../files/actions.dart';
import '../files/source.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../live_resources.dart';
import '../overlay_history_stub.dart' if (dart.library.js_interop) '../overlay_history_web.dart';
import '../queries.dart';
import '../router.dart';
import '../session.dart';
import '../product_layout.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart';
import 'asset_documents.dart';
import 'capsule_refresh.dart';
import 'pod_browser.dart';
import 'vault_editor.dart';
import 'vault_page.dart';

part 'capsule_grid.dart';
part 'capsule_create.dart';
part 'capsule_refresh_view.dart';
part 'pods_page.dart';
part 'pod_management.dart';
part 'capsule_access.dart';

Widget? _toolDescription(Object? tool, Object? name) {
  if (tool case {'description': final String description}) {
    final text = description.trim();
    if (text.isNotEmpty && text != name) return Text(text);
  }
  return null;
}

class _ToolCapsuleDetails extends StatefulWidget {
  const _ToolCapsuleDetails({
    required this.session,
    this.leading,
    required this.name,
    required this.title,
    required this.accountsAction,
    required this.permissionsAction,
    this.historyAction,
  });
  final VoidCallback? accountsAction, permissionsAction, historyAction;
  final String name, title;
  final AppSession session;
  final Widget? leading;
  @override
  State<_ToolCapsuleDetails> createState() => _ToolCapsuleDetailsState();
}

class _ToolCapsuleDetailsState extends State<_ToolCapsuleDetails>
    with LiveResources, ReloadOnReturn, CommandLane, SettingsAsyncAction {
  @override
  AppSession get actionSession => widget.session;
  @override
  void reload() => load(name: widget.name);
  CoreApi get api => widget.session.api;
  Query<Map<String, dynamic>> _details(String name) =>
      widget.session.queries.key(('capsules', name), (api) => api.capsuleInfo(name));
  String? opening;
  Map<String, dynamic>? selected;

  @override
  void initState() {
    super.initState();
    selected = widget.session.queries.peek(_details(widget.name));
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

  Future<void> load({required String name, bool? reset}) => run(() async {
    if (name != selected?['name']) opening = name;
    _mutationFailed = reset != null;
    if (reset != null) {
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

  Future<void> _read(String name, {int? revision}) async {
    final queries = widget.session.queries;
    Future<T> read<T>(Query<T> key) => revision == null ? queries.fetch(key) : queries.fresh(key);
    final details = await read(_details(name));
    if (!mounted) return;
    if (revision != null && (busy || _editing || revision != _revision || widget.name != name)) {
      throw const RetryResource();
    }
    setState(() {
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
      pattern: const Detail(),
      leading: widget.leading,
      heading: SettingsHeading.secondary(widget.title),
      error: error,
      retry: reload,
      children: [
        if (opening != null) ...[
          Section(
            title: l.capsuleTools,
            child: LoadingRegion(
              child: TRSettingsForm(
                children: [
                  for (final width in [.6, .48])
                    TRDisclosureRow.placeholder(
                      label: const LoadingLine(.24),
                      description: LoadingLine(width),
                    ),
                ],
              ),
            ),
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
            child: const LoadingRegion(child: LoadingRows(settings: true, widths: [.4, .5])),
          ),
        ] else if (name != null) ...[
          if (script == null)
            if (tools is! Map || tools.isEmpty)
              Section(title: l.capsuleTools, child: Text(tools is Map ? l.mcpToolCount(0) : l.capsuleInvalid))
            else
              Section(
                title: l.capsuleTools,
                child: TRSettingsForm(
                  children: [
                    for (final e in tools.entries)
                      TRDisclosureRow(
                        key: ValueKey(e.key),
                        label: Text(e.key.toString()),
                        description: _toolDescription(e.value, e.key),
                        content: TRText.selectable(const JsonEncoder.withIndent('  ').convert(e.value)),
                      ),
                  ],
                ),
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
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                label: Text(l.capsuleAccounts),
                leading: const Icon(LucideIcons.keyRound),
                onPressed: widget.accountsAction,
              ),
              TRNavigationRow(
                label: Text(l.capsulePermissions),
                leading: const Icon(LucideIcons.shield),
                onPressed: widget.permissionsAction,
              ),
              if (widget.historyAction != null)
                TRNavigationRow(
                  label: Text(l.capsuleHistory),
                  leading: const Icon(LucideIcons.history),
                  onPressed: widget.historyAction,
                ),
            ],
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
