import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../loading.dart';
import 'settings_page.dart' show SettingsUp;

class PermissionItem {
  const PermissionItem(this.key, this.label, {this.readOnly = false, this.enabled = true, this.description});
  final String key, label;
  final bool readOnly, enabled;
  final String? description;
}

class PermissionGroup {
  const PermissionGroup(this.key, this.label, this.items);
  final String key, label;
  final List<PermissionItem> items;
}

class PermissionEditor extends StatefulWidget {
  const PermissionEditor({
    super.key,
    required this.skills,
    this.profile = false,
    this.agentName,
    this.loading = false,
    required this.policy,
    required this.groups,
    required this.fallback,
    required this.save,
  });
  final bool skills, profile, loading;
  final String? agentName;
  final ToolPolicy policy;
  final List<PermissionGroup> groups;
  final String fallback;
  final Future<ToolPolicy> Function(ToolPolicy) save;

  @override
  State<PermissionEditor> createState() => _PermissionEditorState();
}

enum _Filter { all, available, denied, exceptions }

class _PermissionEditorState extends State<PermissionEditor> {
  final _search = TextEditingController();
  final _expanded = <String, bool>{};
  final _filteredExpansion = <String, bool>{};
  _Filter _filter = _Filter.all;
  late ToolPolicy _base = widget.policy;
  late Map<String, String> _rules = {..._base.rules};
  bool _busy = false;
  bool _saving = false;
  bool get _locked => _busy || widget.loading;
  String? _error;

  String get _root => widget.skills ? 'skill:*' : '*';
  String get _query => _search.text.trim().toLowerCase();
  bool get _filtered => _query.isNotEmpty || _filter != _Filter.all;
  int get _dirty => {..._rules.keys, ..._base.rules.keys}.where((k) => _rules[k] != _base.rules[k]).length;

  @override
  void didUpdateWidget(PermissionEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Never rebase a pending draft onto a newer revision without review.
    if (!_busy && _dirty == 0 && widget.policy.revision > _base.revision) _reset(widget.policy);
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _reset(ToolPolicy policy) {
    _base = policy;
    _rules = {...policy.rules};
    _error = null;
  }

  String _label(String value) {
    final l = context.l10n;
    return switch (value) {
      'auto' =>
        widget.profile
            ? l.permUnrestricted
            : widget.skills
            ? l.permWrite
            : l.permAllow,
      'ask' => widget.skills ? l.permRead : l.permAsk,
      'deny' => widget.skills ? l.permOff : l.permDeny,
      _ => widget.profile ? l.profileInherit : l.permMode,
    };
  }

  String _limit(String value, bool readOnly) => readOnly && value == 'auto' ? 'ask' : value;
  String _default(Map<String, String> rules) => rules[_root] ?? widget.fallback;
  String _effective(PermissionGroup group, PermissionItem item, Map<String, String> rules) =>
      !item.enabled ? 'deny' : _limit(rules[item.key] ?? rules[group.key] ?? _default(rules), item.readOnly);

  void _set(String key, String value) {
    _rules.remove('read:$key');
    if (value == 'inherit') {
      _rules.remove(key);
    } else {
      _rules[key] = value;
    }
  }

  Future<void> _cancel() async {
    if (_busy || _dirty == 0 || !await confirmDiscard(context) || !mounted) return;
    setState(() => _reset(widget.policy.revision > _base.revision ? widget.policy : _base));
  }

  String _scope(AppLocalizations l) {
    final name = widget.agentName?.trim();
    if (!widget.profile) return l.permGlobalScope;
    return name == null || name.isEmpty ? l.permAgentScope : l.permNamedScope(name);
  }

  Future<void> _apply() async {
    if (_locked || _dirty == 0) return;
    final l = context.l10n;
    final affected = widget.groups.fold<int>(
      0,
      (n, g) => n + g.items.where((i) => _effective(g, i, _rules) != _effective(g, i, _base.rules)).length,
    );
    final next = _base.change(rules: {..._rules});
    setState(() => _busy = true);
    try {
      final confirmed = await confirmChange(
        context,
        title: l.permConfirm,
        action: l.commonApply,
        description: [
          widget.skills ? l.permSkills : l.permTools,
          if (widget.profile) ...[
            l.permChangeCounts(_dirty, affected),
            _scope(l),
          ] else
            l.permReview(_dirty, affected),
        ].join('\n'),
      );
      if (!mounted || confirmed != true || ModalRoute.isCurrentOf(context) == false) return;
      setState(() => _saving = true);
      final saved = await widget.save(next);
      if (mounted) setState(() => _reset(saved));
    } on Exception catch (e) {
      if (mounted) {
        setState(() => _error = l.policySaveFailed(e is ApiException ? e.message : l.errorResponse));
      }
    } finally {
      if (mounted) {
        setState(() {
          _busy = false;
          _saving = false;
        });
      }
    }
  }

  Widget _row(
    String key,
    String label,
    String inherited, {
    bool readOnly = false,
    String? description,
    String? id,
    bool enabled = true,
  }) {
    final l = context.l10n;
    final value = enabled ? _limit(_rules[key] ?? 'inherit', readOnly) : 'deny';
    // Search by key still works. Expose the identifier in the open picker,
    // not as a permanent third line on each enabled row.
    final hint =
        !enabled || readOnly || (id != null && _query.isNotEmpty && id.toLowerCase().contains(_query))
        ? description ?? id
        : null;
    final detail = [
      if (id != null && id != label && id != hint) id,
      if (description != null && hint == null) description,
    ].join(' · ');
    if (widget.loading) {
      return TRSelect<String>.loading(
        key: ValueKey(key),
        label: label,
        inlineValue: true,
        helperText: hint,
        loadingLabel: l.demoLoading,
      );
    }
    return TRSelect<String>.controlled(
      key: ValueKey(key),
      label: label,
      inlineValue: true,
      helperText: hint,
      presentation: TRSelectPresentation.adaptive(context),
      enabled: enabled && !_locked,
      value: value,
      items: [
        TRSelectItem(
          value: 'inherit',
          description: detail.isEmpty ? null : detail,
          label: inherited == 'inherit'
              ? (key == _root ? _label('inherit') : l.policyUseDefault)
              : l.permInherited(_label(_limit(inherited, readOnly))),
        ),
        for (final v in ['auto', 'ask', 'deny'])
          if (!readOnly || v != 'auto') TRSelectItem(value: v, label: _label(v)),
      ],
      onValueChange: (v) {
        if (!_locked && v != null && value != v) setState(() => _set(key, v));
      },
    );
  }

  Widget _group(PermissionGroup group, List<PermissionItem> items) {
    final l = context.l10n;
    if (widget.loading) {
      return TRDisclosureRow.placeholder(label: Text(group.label), description: const LoadingLine(.4));
    }
    final id = group.key == _root ? '${group.key}:${group.label}' : group.key;
    final expansion = _filtered ? _filteredExpansion : _expanded;
    final inherited = _rules[group.key] ?? _default(_rules);
    final immutable = group.key == 'skill:system:*' || group.key == 'skill:project:*';
    final available = items.where((i) => _effective(group, i, _rules) != 'deny').length;
    final exceptions = items.where((i) => _rules.containsKey(i.key)).length;
    final summary = [
      if (items.isNotEmpty)
        l.permSummary(available, items.length)
      else if (!_rules.containsKey(group.key))
        _label(_limit(inherited, immutable)),
      if (group.key != _root && _rules.containsKey(group.key)) _label(_limit(inherited, immutable)),
      if (exceptions > 0) l.policyExceptionCount(exceptions),
    ].join(' · ');
    Widget row(PermissionItem i) => _row(
      i.key,
      i.label,
      inherited,
      readOnly: i.readOnly,
      enabled: i.enabled,
      id: widget.skills || i.key.startsWith('service:') ? null : i.key,
      description: i.description,
    );
    const preview = 3;
    return TRDisclosureRow(
      key: ValueKey('group:$id'),
      label: Text(group.label),
      description: Text(summary),
      open: expansion[id] ?? _filtered,
      onOpenChange: (open) => setState(() => expansion[id] = open),
      content: TRDividedRows(
        children: [
          if ((!_filtered || items.isEmpty) && group.key != _root)
            _row(
              group.key,
              l.permGroup,
              _default(_rules),
              readOnly: immutable,
              description: group.key == 'skill:system:*' ? l.permSystem : null,
            ),
          if (!_filtered && exceptions > 0)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TRButton(
                appearance: AppAction.auxiliary,
                onPressed: _busy
                    ? null
                    : () => setState(() {
                        for (final item in group.items) {
                          _rules.remove(item.key);
                        }
                      }),
                child: Text(l.permClear),
              ),
            ),
          for (final item in items.take(_filtered ? items.length : preview)) row(item),
          if (!_filtered && items.length > preview)
            TRDisclosureButton(
              label: Text(l.permMore(items.length - preview)),
              content: TRDividedRows(children: items.skip(preview).map(row).toList()),
            ),
        ],
      ),
    );
  }

  Widget _bulk(List<PermissionItem> matches) {
    final l = context.l10n;
    final filtered = _filtered;
    final query = _query;
    final filter = _filter;
    // A filtered operation is a snapshot of exact keys, never a wildcard.
    final keys = {
      if (!filtered)
        for (final k in _rules.keys)
          if (k != _root && k.startsWith('skill:') == widget.skills) k,
      if (!filtered)
        for (final g in widget.groups)
          if (g.key != _root) g.key,
      for (final item in matches) item.key,
    };
    void change(String? value) {
      if (!mounted || _locked || query != _query || filter != _filter) return;
      setState(() {
        for (final key in keys) {
          _rules.remove(key);
        }
        if (value == null) return;
        if (!filtered) {
          _set(_root, value);
        } else {
          for (final item in matches) {
            _set(item.key, _limit(value, item.readOnly));
          }
        }
      });
    }

    return TRMenu(
      enabled: !_locked && (!filtered || matches.isNotEmpty),
      trigger: Row(
        mainAxisSize: MainAxisSize.min,
        spacing: TRLayoutGap.caption,
        children: [
          Flexible(child: Text(filtered ? l.permResults(matches.length) : l.permBulk)),
          const Icon(LucideIcons.chevronDown),
        ],
      ),
      menuChildren: [
        if (!filtered && keys.any(_rules.containsKey)) TRMenuGroupLabel(child: Text(l.permBulkWarning)),
        TRMenuItem(onPressed: () => change('inherit'), child: Text(l.policyUseDefault)),
        for (final v in ['auto', 'ask', 'deny'])
          if (v != 'auto' || !filtered || matches.any((i) => !i.readOnly))
            TRMenuItem(onPressed: () => change(v), child: Text(_label(v))),
        if (!filtered && keys.any(_rules.containsKey)) ...[
          const TRMenuSeparator(),
          TRMenuItem(onPressed: () => change(null), child: Text(l.permClear)),
        ],
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final dirty = _dirty;
    final query = _query;
    bool match(String text) => text.toLowerCase().contains(query);
    final counts = {for (final f in _Filter.values) f: 0};
    final results = <PermissionGroup, List<PermissionItem>>{};
    for (final g in widget.groups) {
      final whole = match(g.label) || match(g.key);
      final items = <PermissionItem>[];
      for (final i in g.items) {
        if (!whole && !match(i.key) && !match(i.label) && !match(i.description ?? '')) continue;
        final access = _effective(g, i, _rules) == 'deny' ? _Filter.denied : _Filter.available;
        final filters = [_Filter.all, access, if (_rules.containsKey(i.key)) _Filter.exceptions];
        for (final f in filters) {
          counts[f] = counts[f]! + 1;
        }
        if (filters.contains(_filter)) items.add(i);
      }
      if (items.isNotEmpty || !_filtered || (g.items.isEmpty && whole && _filter == _Filter.all)) {
        results[g] = items;
      }
    }
    final matches = results.values.expand((i) => i).where((i) => i.enabled).toList();
    final labels = {
      _Filter.all: l.permAll,
      _Filter.available: l.permAvailable,
      _Filter.denied: widget.skills ? l.permOff : l.permDenied,
      _Filter.exceptions: l.permExceptions,
    };
    return PopScope<void>(
      canPop: !_busy && dirty == 0,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || _busy) return;
        if (await confirmDiscard(context) && context.mounted) Navigator.pop(context);
      },
      child: SettingsPage(
        leading: const SettingsUp(),
        heading: SettingsHeading.secondary(widget.skills ? l.permSkills : l.permTools, readingColumn: true),
        pattern: Workspace([
          if (dirty > 0) ...[
            TRPaneAction(label: l.commonCancel, icon: LucideIcons.x, onPressed: _busy ? null : _cancel),
            TRPaneAction(
              label: l.permApply(dirty),
              intent: AppAction.commit,
              onPressed: _busy ? null : _apply,
              loading: _saving,
            ),
          ],
        ]),
        error: _error,
        children: [
          TRFlowColumn.related(
            children: [
              Semantics(container: true, child: AppText.support(_scope(l))),
              TRSettingsForm(children: [_row(_root, l.permDefault, widget.fallback)]),
              AppText.support(widget.skills ? l.permNewSkills : l.permNewTools),
            ],
          ),
          TRFlowColumn.related(
            children: [
              Semantics(
                container: true,
                child: TRTextField(
                  appearance: TRFieldAppearance.ghost,
                  controller: _search,
                  enabled: !_locked,
                  placeholder: widget.skills ? l.permSearchSkills : l.permSearchTools,
                  leadingIcon: LucideIcons.search,
                  textInputAction: TextInputAction.search,
                  onChanged: (_) => setState(_filteredExpansion.clear),
                  trailingAction: _search.text.isEmpty
                      ? null
                      : TRFieldAction(
                          icon: LucideIcons.x,
                          label: l.filesClear,
                          onPressed: () => setState(() {
                            _search.clear();
                            _filteredExpansion.clear();
                          }),
                        ),
                ),
              ),
              TRActionGroup(
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TRMenu(
                    enabled: !_locked,
                    trigger: Row(
                      mainAxisSize: MainAxisSize.min,
                      spacing: TRLayoutGap.caption,
                      children: [
                        if (TRAdaptiveWidthClass.fromWidth(MediaQuery.sizeOf(context).width) !=
                            TRAdaptiveWidthClass.compact)
                          const Icon(LucideIcons.listFilter),
                        Flexible(
                          child: Text(
                            widget.loading ? labels[_filter]! : '${labels[_filter]} ${counts[_filter]}',
                          ),
                        ),
                        const Icon(LucideIcons.chevronDown),
                      ],
                    ),
                    menuChildren: [
                      for (final f in _Filter.values)
                        TRMenuRadioItem<_Filter>(
                          groupValue: _filter,
                          value: f,
                          closeOnActivate: true,
                          onChanged: (next) {
                            if (next == null || _locked) return;
                            setState(() {
                              _filter = next;
                              _filteredExpansion.clear();
                            });
                          },
                          child: Text('${labels[f]} ${counts[f]}'),
                        ),
                    ],
                  ),
                  _bulk(matches),
                ],
              ),
              if (results.isEmpty && _filtered)
                SettingsEmptyState.clearFilters(
                  l.viewerNoMatches,
                  description: l.searchClear,
                  clear: () => setState(() {
                    _filter = _Filter.all;
                    _search.clear();
                    _filteredExpansion.clear();
                  }),
                )
              else if (results.isEmpty)
                AppText.support(l.viewerNoMatches)
              else
                TRSettingsForm(children: [for (final e in results.entries) _group(e.key, e.value)]),
            ],
          ),
        ],
      ),
    );
  }
}
