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
import '../editor.dart' show AppEditor, showAdaptiveEditor;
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
import 'agent_permissions.dart' show openPermissions;
import 'permission_editor.dart' show PermissionScope;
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
    required this.editAction,
    required this.policyAction,
    required this.permissionsAction,
    this.historyAction,
  });
  final VoidCallback? editAction, policyAction, accountsAction, permissionsAction, historyAction;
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
      heading: SettingsHeading.secondary(widget.title, readingColumn: true),
      error: error,
      retry: reload,
      children: [
        if (opening != null) ...[
          Section(
            title: l.capsuleConnections,
            child: const LoadingRegion(
              child: LoadingRows(
                settings: true,
                widths: [.4, .52, .48],
                leading: Icon(LucideIcons.shield),
                trailing: Icon(LucideIcons.chevronRight),
              ),
            ),
          ),
          const LoadingRegion(
            child: LoadingRows(
              settings: true,
              widths: [.5, .42],
              leading: Icon(LucideIcons.pencil),
              trailing: Icon(LucideIcons.chevronRight),
            ),
          ),
          Section(
            title: l.sourceData,
            description: l.capsulesPrivateStorage('…'),
            child: const LoadingRegion(child: LoadingRows(settings: true, widths: [.4, .5])),
          ),
        ] else if (name != null) ...[
          Section.list(
            title: l.capsuleConnections,
            children: [
              ..._accessRows(
                l,
                busy: busy,
                policy: widget.policyAction,
                permissions: widget.permissionsAction,
                accounts: widget.accountsAction,
              ),
            ],
          ),
          TRSettingsGroup(
            children: [
              TRNavigationRow(
                label: Text(l.capsuleEditInfo),
                leading: const Icon(LucideIcons.pencil),
                onPressed: busy ? null : widget.editAction,
              ),
              if (widget.historyAction != null)
                TRNavigationRow(
                  label: Text(l.capsuleHistory),
                  leading: const Icon(LucideIcons.history),
                  onPressed: busy ? null : widget.historyAction,
                ),
            ],
          ),
          Section.list(
            title: l.capsuleDeveloper,
            children: [
              if (sources.isNotEmpty)
                TRNavigationRow(
                  label: Text(l.capsuleSourceCode),
                  description: Text(l.skillsFileCount(sources.length)),
                  leading: const Icon(LucideIcons.folder),
                  onPressed: busy ? null : () => _sources(data!, sources, script != null),
                ),
              if (grants.isNotEmpty)
                TRDisclosureRow(
                  label: Text(l.capsulesRequestedAccess),
                  leading: const Icon(LucideIcons.shieldCheck),
                  content: TRText.selectable(grants.join('\n')),
                ),
              if (script == null && tools is! Map) Text(l.capsuleInvalid),
              if (tools is Map)
                for (final e in tools.entries)
                  TRDisclosureRow(
                    key: ValueKey(e.key),
                    leading: const Icon(LucideIcons.squareFunction),
                    label: Text(e.key.toString()),
                    description: _toolDescription(e.value, e.key),
                    content: TRText.selectable(const JsonEncoder.withIndent('  ').convert(e.value)),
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

List<Widget> _accessRows(
  AppLocalizations l, {
  required bool busy,
  required VoidCallback? policy,
  required VoidCallback? permissions,
  required VoidCallback? accounts,
}) => [
  TRNavigationRow(
    label: Text(l.capsuleRunPolicy),
    leading: const Icon(LucideIcons.play),
    onPressed: busy ? null : policy,
  ),
  TRNavigationRow(
    label: Text(l.capsulePermissions),
    leading: const Icon(LucideIcons.shield),
    onPressed: busy ? null : permissions,
  ),
  TRNavigationRow(
    label: Text(l.capsuleAccounts),
    leading: const Icon(LucideIcons.keyRound),
    onPressed: busy ? null : accounts,
  ),
];
