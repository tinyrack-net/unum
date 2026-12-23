import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../core_client.dart';
import '../editor.dart';
import 'settings_page.dart' show SettingsUp;
import '../l10n/localization.dart';
import '../settings_framework.dart';
import '../text_roles.dart';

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
    required this.policy,
    required this.groups,
    required this.fallback,
    required this.save,
  });
  final bool skills, profile;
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

  Future<void> _apply() async {
    if (_busy || _dirty == 0) return;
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
        description: widget.profile ? l.permProfileReview : l.permReview(_dirty, affected),
      );
      if (!mounted || confirmed != true || ModalRoute.isCurrentOf(context) == false) return;
      final saved = await widget.save(next);
      if (mounted) setState(() => _reset(saved));
    } on Exception catch (e) {
      if (mounted) {
        setState(() => _error = l.policySaveFailed(e is ApiException ? e.message : l.errorResponse));
      }
    } finally {
      if (mounted) setState(() => _busy = false);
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
    final text = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      spacing: TRLayoutGap.caption,
      children: [
        TRText(label, weight: TRTextWeight.medium),
        if (id != null && id != label && id != description) AppText.support(id, truncate: true),
        if (description != null)
          AppText.support(
            description,
            maxLines: id == null ? null : 2,
            overflow: id == null ? null : TextOverflow.ellipsis,
          ),
      ],
    );
    final select = Semantics(
      label: label,
      child: TRSelect<String>.controlled(
        key: ValueKey(key),
        presentation: TRSelectPresentation.adaptive(context),
        enabled: enabled && !_busy,
        value: value,
        items: [
          TRSelectItem(
            value: 'inherit',
            label: inherited == 'inherit'
                ? (key == _root ? _label('inherit') : l.policyUseDefault)
                : l.permInherited(_label(_limit(inherited, readOnly))),
          ),
          for (final v in ['auto', 'ask', 'deny'])
            if (!readOnly || v != 'auto') TRSelectItem(value: v, label: _label(v)),
        ],
        onValueChange: (v) {
          if (!_busy && v != null && value != v) setState(() => _set(key, v));
        },
      ),
    );
    return LayoutBuilder(
      builder: (context, c) => c.maxWidth < TRMeasurements.inlinePanelWidth
          ? TRFlowColumn.related(mainAxisSize: MainAxisSize.max, children: [text, select])
          : Row(
              spacing: TRLayoutGap.group,
              children: [
                Expanded(child: text),
                SizedBox(width: TRMeasurements.measureMd, child: select),
              ],
            ),
    );
  }

  Widget _group(PermissionGroup group, List<PermissionItem> items) {
    final l = context.l10n;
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
      if (_rules.containsKey(group.key)) _label(_limit(inherited, immutable)),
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
            _row(group.key, l.permGroup, _default(_rules), readOnly: immutable),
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
      if (_busy) return;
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
      enabled: !_busy && (!filtered || matches.isNotEmpty),
      trigger: Text(filtered ? l.permResults(matches.length) : l.permBulk),
      menuChildren: [
        TRMenuItem(onPressed: () => change('inherit'), child: Text(l.policyUseDefault)),
        for (final v in ['auto', 'ask', 'deny'])
          if (v != 'auto' || !filtered || matches.any((i) => !i.readOnly))
            TRMenuItem(onPressed: () => change(v), child: Text(_label(v))),
        if (!filtered && keys.any(_rules.containsKey))
          TRMenuItem(onPressed: () => change(null), child: Text(l.permClear)),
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
        heading: SettingsHeading.secondary(widget.skills ? l.permSkills : l.permTools),
        pattern: Workspace([
          if (dirty > 0) ...[
            TRPaneAction(label: l.commonCancel, icon: LucideIcons.x, onPressed: _busy ? null : _cancel),
            TRPaneAction(
              label: l.permApply(dirty),
              intent: AppAction.commit,
              onPressed: _busy ? null : _apply,
              loading: _busy,
            ),
          ],
        ]),
        error: _error,
        children: [
          TRSettingsForm(
            children: [
              _row(
                _root,
                l.permDefault,
                widget.fallback,
                description: [
                  if (widget.profile) l.profileLimits,
                  widget.skills ? l.permNewSkills : l.permNewTools,
                ].join(' '),
              ),
            ],
          ),
          TRFlowColumn.related(
            children: [
              TRTextField(
                controller: _search,
                enabled: !_busy,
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
              TRActionGroup(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  for (final f in _Filter.values)
                    TRButton(
                      appearance: AppAction.filter(f == _filter),
                      onPressed: _busy
                          ? null
                          : () => setState(() {
                              _filter = f;
                              _filteredExpansion.clear();
                            }),
                      child: Text('${labels[f]} ${counts[f]}'),
                    ),
                  _bulk(matches),
                ],
              ),
              if (matches.any((i) => i.readOnly)) AppText.support(l.permSystem),
              if (results.isEmpty)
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
