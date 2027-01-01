import 'package:go_router/go_router.dart';
import 'package:intl/intl.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../loading.dart';
import '../router.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../widgets.dart';
import 'settings_page.dart';

class ResourceSettings extends StatefulWidget {
  const ResourceSettings({required this.session, this.leading, super.key});
  final AppSession session;
  final Widget? leading;
  @override
  State<ResourceSettings> createState() => _ResourceSettingsState();
}

class _ResourceSettingsState extends State<ResourceSettings> with CommandLane, SettingsEditorController {
  AdminResources? _data;
  final _fields = <String, TextEditingController>{};
  String? _error;
  bool _conflict = false;
  final _banner = GlobalKey();
  @override
  bool get saving => commandBusy;
  @override
  bool get dirty => _data?.settings.any((s) => _fields[s.key]!.text != '${s.value}') ?? false;
  int? _value(ResourceSetting s) {
    final text = _fields[s.key]!.text;
    if (!RegExp(r'^\d+$').hasMatch(text)) return null;
    final n = int.tryParse(text, radix: 10);
    return n != null && n >= s.min && n <= s.max ? n : null;
  }

  @override
  void initState() {
    super.initState();
    protect(widget.session, SettingsDraft.resources);
    _load();
  }

  @override
  void dispose() {
    for (final c in _fields.values) {
      c.dispose();
    }
    super.dispose();
  }

  void _load() => _request();
  void _request({Map<String, int>? values}) {
    final session = widget.session;
    runCommand(
      () async {
        try {
          if (values == null) {
            final me = await session.api.me();
            if (!mounted) return;
            if (me.role != AccountRole.admin) {
              releaseDraft();
              _data = null;
              context.go(Routes.settingsCategory(SettingsCategory.account));
              return;
            }
          }
          final data = values == null
              ? await session.api.adminResources()
              : await session.api.updateAdminResources(_data!.revision, values);
          if (!mounted) return;
          for (final s in data.settings) {
            (_fields[s.key] ??= TextEditingController()).text = '${s.value}';
          }
          _data = data;
          _conflict = false;
        } catch (e) {
          if (!mounted) return;
          final l = context.l10n;
          if (e is ApiException && e.unauthorized) {
            await session.unauthorized();
            return;
          }
          if (e is ApiException && e.status == 403) {
            releaseDraft();
            _data = null;
            context.go(Routes.settingsCategory(SettingsCategory.account));
            return;
          }
          if (values != null && e is ApiException && e.status == 409) {
            _conflict = true;
            _error = l.resourcesConflict;
          } else {
            _error = values == null ? l.resourcesLoadError : l.resourcesSaveError;
          }
        }
      },
      onStart: () => _error = null,
      onFinish: () {
        if (_error == null) return;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_banner.currentContext case final target?) Scrollable.ensureVisible(target);
        });
      },
      confirm: values == null && dirty ? () => confirmDiscard(context) : null,
    );
  }

  String _label(AppLocalizations l, String key) => switch (key) {
    'heapMiB' => l.resourcesHeap,
    'activeSeconds' => l.resourcesActive,
    'wallSeconds' => l.resourcesWall,
    'workers' => l.resourcesWorkers,
    'sqlCalls' => l.resourcesSqlCalls,
    'sqlMillis' => l.resourcesSqlMillis,
    'dataCalls' => l.resourcesDataCalls,
    'toolCalls' => l.resourcesToolCalls,
    'fetchSeconds' => l.resourcesFetch,
    'connectSeconds' => l.resourcesConnect,
    'browserTabs' => l.resourcesTabs,
    'browserWaitSeconds' => l.resourcesWait,
    'toolResponseMiB' => l.resourcesResponse,
    'toolTotalMiB' => l.resourcesTotal,
    'fetchStreams' => l.resourcesFetchStreams,
    'readIdleSeconds' => l.resourcesReadIdle,
    'writeIdleSeconds' => l.resourcesWriteIdle,
    'bridgeIdleSeconds' => l.resourcesBridgeIdle,
    'transferSeconds' => l.resourcesTransfer,
    _ => key,
  };
  String _unit(AppLocalizations l, String? unit, {bool items = false}) => switch (unit) {
    'count' => items ? l.resourcesWorkerUnit : l.resourcesCount,
    's' => l.resourcesSeconds,
    _ => unit ?? '',
  };
  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final data = _data;
    final fields = data?.settings ?? const <ResourceSetting>[];
    const calls = {'sqlCalls', 'sqlMillis', 'dataCalls', 'toolCalls'};
    const external = {
      'fetchSeconds',
      'connectSeconds',
      'browserTabs',
      'browserWaitSeconds',
      'toolResponseMiB',
      'toolTotalMiB',
      'fetchStreams',
      'readIdleSeconds',
      'writeIdleSeconds',
      'bridgeIdleSeconds',
      'transferSeconds',
    };
    final values = {for (final s in fields) s.key: ?_value(s)};
    final editing = Editing(
      label: l.commonSave,
      busy: saving,
      showSaveProgress: data != null,
      dirty: dirty,
      valid: !_conflict && fields.isNotEmpty && values.length == fields.length,
      save: () => _request(values: values),
    );
    Widget field(ResourceSetting s) {
      final unit = _unit(l, s.unit, items: const {'workers', 'browserTabs', 'fetchStreams'}.contains(s.key));
      return TRTextField(
        key: ValueKey(s.key),
        controller: _fields[s.key],
        inlineValue: true,
        label: '${_label(l, s.key)} ($unit)',
        helperText: [
          l.resourcesDefault(s.defaultValue),
          if (s.key == 'fetchStreams') l.resourcesStreamsScope,
          if (s.key == 'transferSeconds') l.resourcesTransferZero,
        ].join(' · '),
        keyboardType: TextInputType.number,
        textInputAction: TextInputAction.done,
        onChanged: (_) => setState(() {
          if (!_conflict) _error = null;
        }),
        onSubmitted: (_) => editing.onSave?.call(),
        errorText: values.containsKey(s.key) ? null : l.resourcesRange(s.max, s.min),
      );
    }

    final date = DateFormat.yMd(l.localeName).add_Hms();
    return SettingsPage(
      leading: widget.leading,
      heading: const SettingsHeading.category(SettingsCategory.resources),
      pattern: editing,
      children: [
        if (_error case final message?)
          SettingsErrorState(message, key: _banner, retry: data == null ? _load : null),
        if (data == null && _error == null)
          const LoadingRows(settings: true, description: true, disclosure: false, widths: [.5, .4, .6, .5]),
        if (data != null) ...[
          Section(
            title: l.resourcesExecution,
            description: l.resourcesDescription,
            footer: [
              TRButton(
                onPressed: _conflict
                    ? _load
                    : fields.any((s) => _fields[s.key]!.text != '${s.defaultValue}')
                    ? () => setState(() {
                        for (final s in fields) {
                          _fields[s.key]!.text = '${s.defaultValue}';
                        }
                        _error = null;
                      })
                    : null,
                child: Text(_conflict ? l.resourcesReload : l.resourcesRestore),
              ),
            ],
            child: TRSettingsForm(
              children: [
                for (final s in fields)
                  if (!calls.contains(s.key) && !external.contains(s.key)) field(s),
              ],
            ),
          ),
          if (fields.any((s) => external.contains(s.key)))
            Section.list(
              title: l.resourcesExternal,
              children: [
                for (final s in fields)
                  if (external.contains(s.key)) field(s),
              ],
            ),
          Section.list(
            title: l.resourcesCalls,
            description: l.resourcesUnlimited,
            children: [
              for (final s in fields)
                if (calls.contains(s.key)) field(s),
            ],
          ),
          if (data.catalog.isNotEmpty) _ResourceCatalog(data.catalog),
          Section(
            title: l.resourcesRecent,
            description: l.resourcesHistory,
            trailing: _conflict ? null : TRButton(onPressed: _load, child: Text(l.resourcesReload)),
            child: data.recent.isEmpty
                ? SettingsEmptyState(l.resourcesEmpty)
                : TRSettingsGroup(
                    children: [
                      for (final e in data.recent)
                        TRNavigationRow.staticContent(
                          key: ValueKey(e.id),
                          label: Text(e.code),
                          description: Text(
                            [
                              date.format(e.at),
                              if (e.actual != null)
                                l.resourcesActual('${e.actual} ${_unit(l, e.unit)}'.trim()),
                              if (e.limit != null) l.resourcesLimit('${e.limit} ${_unit(l, e.unit)}'.trim()),
                            ].join(' · '),
                          ),
                        ),
                    ],
                  ),
          ),
        ],
      ],
    );
  }
}

class _ResourceCatalog extends StatefulWidget {
  const _ResourceCatalog(this.entries);
  final List<ResourceLimit> entries;

  @override
  State<_ResourceCatalog> createState() => _ResourceCatalogState();
}

class _ResourceCatalogState extends State<_ResourceCatalog> {
  final _search = TextEditingController();
  String _query = '';
  final _expanded = <String>{};
  final _collapsedMatches = <String>{};

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    String group(String id) => switch (id) {
      'runtime' => l.resourcesRuntime,
      'storage' => l.resourcesStorage,
      'network' => l.resourcesNetwork,
      'capsule' => l.resourcesCapsule,
      'browser' => l.resourcesBrowser,
      'agent' => l.resourcesAgent,
      'scheduler' => l.resourcesScheduler,
      _ => id,
    };
    String kind(String id) => switch (id) {
      'fixed' => l.resourcesFixed,
      'security' => l.resourcesSecurity,
      'engine' => l.resourcesEngine,
      'deferred' => l.resourcesDeferred,
      _ => id,
    };
    String reason(String id) => switch (id) {
      'memory' => l.resourcesReasonMemory,
      'wire' => l.resourcesReasonWire,
      'storage' => l.resourcesReasonStorage,
      'isolation' => l.resourcesReasonIsolation,
      'scheduling' => l.resourcesReasonScheduling,
      'output' => l.resourcesReasonOutput,
      'protocol' => l.resourcesReasonProtocol,
      'input' => l.resourcesReasonInput,
      'transfer' => l.resourcesReasonTransfer,
      _ => id,
    };
    final groups = <String, List<ResourceLimit>>{};
    for (final e in widget.entries) {
      if (_query.isNotEmpty &&
          ![
            e.key,
            e.value,
            e.group,
            group(e.group),
            e.kind,
            kind(e.kind),
            e.reason,
            reason(e.reason),
          ].any((s) => s.toLowerCase().contains(_query))) {
        continue;
      }
      (groups[e.group] ??= []).add(e);
    }
    return Section.list(
      title: l.resourcesCatalog,
      children: [
        TRTextField(
          key: const ValueKey('limitsSearch'),
          controller: _search,
          label: l.resourcesCatalogSearch,
          onChanged: (text) => setState(() {
            _query = text.trim().toLowerCase();
            _collapsedMatches.clear();
          }),
        ),
        if (groups.isEmpty) TRNavigationRow.staticContent(label: Text(l.commandNone)),
        for (final MapEntry(key: id, value: entries) in groups.entries)
          TRDisclosureRow(
            key: ValueKey('limits:$id'),
            label: Text(group(id)),
            summary: Text('${entries.length}'),
            open: _query.isEmpty ? _expanded.contains(id) : !_collapsedMatches.contains(id),
            onOpenChange: (open) => setState(() {
              if (_query.isEmpty) {
                open ? _expanded.add(id) : _expanded.remove(id);
              } else {
                open ? _collapsedMatches.remove(id) : _collapsedMatches.add(id);
              }
            }),
            content: TRDividedRows(
              children: [
                for (final e in entries)
                  TRNavigationRow.staticContent(
                    label: Text(e.value),
                    description: Text('${e.key} · ${kind(e.kind)}\n${reason(e.reason)}'),
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
