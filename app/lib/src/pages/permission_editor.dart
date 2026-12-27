import 'package:flutter/foundation.dart' show mapEquals;
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../action_roles.dart';
import '../command_lane.dart';
import '../core_client.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../session.dart';
import '../settings_framework.dart';
import '../text_roles.dart';
import '../widgets.dart' show Section;
import 'settings_page.dart' show SettingsUp;

class PermissionItem {
  const PermissionItem(
    this.key,
    this.label, {
    this.readOnly = false,
    this.enabled = true,
    this.reads = false,
    this.pattern = false,
    this.global,
    this.description,
  });
  final String key, label;

  /// [readOnly] caps the choice below Allow. [reads] marks a service tool that
  /// a remembered read (`read:<key>`) still covers.
  final bool readOnly, enabled, reads;

  /// A stored wildcard outside the catalog. Bulk changes only touch exact keys.
  final bool pattern;

  /// The global decision that an agent profile can only tighten.
  final String? global;
  final String? description;
}

/// The key a rule controls: a remembered read belongs to its tool.
String permissionKey(String rule) => rule.startsWith('read:') ? rule.substring(5) : rule;

class PermissionGroup {
  const PermissionGroup(this.key, this.label, this.items);
  final String key, label;
  final List<PermissionItem> items;
}

class PermissionEditor extends StatefulWidget {
  const PermissionEditor({
    super.key,
    required this.session,
    required this.draft,
    this.ownerDirty,
    required this.skills,
    this.profile = false,
    this.agentName,
    this.service,
    this.loading = false,
    required this.policy,
    required this.groups,
    required this.fallback,
    this.save,
    this.onDraft,
  }) : assert((save == null) != (onDraft == null));
  final AppSession session;

  /// The exit guard of the route this page covers.
  final SettingsDraft draft;

  /// Whether the covered page has unsaved edits. Leaving the route loses them
  /// too, while Back only leaves this page.
  final bool Function()? ownerDirty;
  final bool skills, profile, loading;
  final String? agentName;

  /// Limits the editor to one service, e.g. `service:<id>:*`. Rules outside it
  /// stay in the document untouched.
  final String? service;
  final ToolPolicy policy;
  final List<PermissionGroup> groups;
  final String fallback;

  /// Writes the rules. Without it the page below owns them: every change goes
  /// to [onDraft], and that page's Save writes them with its other fields.
  final Future<ToolPolicy> Function(ToolPolicy)? save;
  final ValueChanged<Map<String, String>>? onDraft;

  @override
  State<PermissionEditor> createState() => _PermissionEditorState();
}

enum _Filter { all, available, denied, exceptions }

/// The matching rows of one group; [group] adds its own default.
typedef _Result = ({bool group, List<PermissionItem> items});

class _PermissionEditorState extends State<PermissionEditor> with CommandLane, SettingsEditorController {
  final _search = TextEditingController();
  final _errorKey = GlobalKey();
  final _expanded = <String>{};

  /// Rows edited under the current query and filter. They stay visible even
  /// when their new value no longer matches.
  final _kept = <String>{};
  _Filter _filter = _Filter.all;
  bool _searching = false;
  late ToolPolicy _base = widget.policy;
  late Map<String, String> _rules = {..._base.rules};
  String? _error;

  @override
  bool get saving => commandBusy;
  @override
  bool get dirty => _unsaved || (widget.ownerDirty?.call() ?? false);

  /// Edits that only this page holds and Back would lose.
  bool get _unsaved => widget.onDraft == null && _changed;
  bool get _locked => saving || widget.loading;

  String get _root => widget.service ?? (widget.skills ? 'skill:*' : '*');
  bool _inScope(String key) {
    final service = widget.service;
    if (service == null) return key.startsWith('skill:') == widget.skills;
    return permissionKey(key).startsWith(service.substring(0, service.length - 1));
  }

  String get _query => _search.text.trim().toLowerCase();
  bool get _filtered => _query.isNotEmpty || _filter != _Filter.all;
  bool get _changed => !mapEquals(_rules, _base.rules);

  @override
  void initState() {
    super.initState();
    protect(widget.session, widget.draft);
  }

  @override
  void didUpdateWidget(PermissionEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Never rebase a pending draft onto a newer revision without review.
    if (oldWidget.loading && !widget.loading ||
        !saving && !_changed && widget.policy.revision > _base.revision) {
      _reset(widget.policy);
    }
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

  void _browse({_Filter? filter, bool clearSearch = false}) => setState(() {
    _filter = filter ?? _filter;
    if (clearSearch) {
      _search.clear();
      _searching = false;
    }
    _kept.clear();
  });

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
  String _outer(Map<String, String> rules) => (widget.service == null ? null : rules['*']) ?? widget.fallback;
  String _default(Map<String, String> rules) => rules[_root] ?? _outer(rules);
  String _inherited(PermissionGroup group, Map<String, String> rules, [PermissionItem? item]) =>
      rules[extendedPermissions[item?.key]] ?? rules[group.key] ?? _default(rules);

  /// The item's own rule. Like the server, a remembered read yields to an exact
  /// rule and to an inherited block.
  String? _own(PermissionGroup group, PermissionItem item, Map<String, String> rules) =>
      rules[item.key] ??
      (!widget.profile &&
              item.reads &&
              rules['read:${item.key}'] == 'auto' &&
              _inherited(group, rules) != 'deny'
          ? 'auto'
          : null);

  static int _rank(String? value) => switch (value) {
    'deny' => 2,
    'ask' => 1,
    _ => 0,
  };

  /// The global decision when it is stricter than the profile's draft.
  String? _cap(PermissionGroup group, PermissionItem item, Map<String, String> rules) {
    if (!widget.profile || !item.enabled) return null;
    final draft = _rank(_own(group, item, rules) ?? _inherited(group, rules, item));
    return _rank(item.global) > (item.readOnly && draft == 0 ? 1 : draft) ? item.global : null;
  }

  String _effective(PermissionGroup group, PermissionItem item, Map<String, String> rules) => !item.enabled
      ? 'deny'
      : _cap(group, item, rules) ??
            _limit(_own(group, item, rules) ?? _inherited(group, rules, item), item.readOnly);

  void _edit(VoidCallback change) {
    setState(change);
    widget.onDraft?.call({..._rules});
  }

  void _set(String key, String value) {
    _kept.add(key);
    _rules.remove('read:$key');
    if (value == 'inherit') {
      _rules.remove(key);
    } else {
      _rules[key] = value;
    }
  }

  String _scope(AppLocalizations l) {
    final name = widget.agentName?.trim();
    if (!widget.profile) return l.permGlobalScope;
    return name == null || name.isEmpty ? l.permAgentScope : l.permNamedScope(name);
  }

  Future<void> _save() async {
    final write = widget.save;
    if (write == null || _locked || !_changed) return;
    final l = context.l10n;
    final next = _base.change(rules: {..._rules});
    var saved = false;
    await runCommand(() async {
      try {
        final result = await write(next);
        if (!mounted) return;
        _reset(result);
        saved = true;
      } on Exception catch (e) {
        _error = switch (e) {
          ApiException(status: 409) => l.draftConflict,
          ApiException(:final message) => l.policySaveFailed(message),
          _ => l.policySaveFailed(l.errorResponse),
        };
      }
    }, onStart: () => _error = null);
    if (!mounted) return;
    if (saved) {
      TRToast.show(context, message: l.instructionsSaved, variant: TRStatusVariant.success);
      return;
    }
    // The list may be scrolled far below the message.
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_errorKey.currentContext case final target?) Scrollable.ensureVisible(target, alignment: 0.1);
    });
  }

  Widget _row(
    String key,
    String label,
    String inherited, {
    bool readOnly = false,
    String? description,
    String? id,
    String? own,
    String? cap,
    bool enabled = true,
  }) {
    final l = context.l10n;
    final value = enabled ? _limit(own ?? _rules[key] ?? 'inherit', readOnly) : 'deny';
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
    final helper = [if (cap != null) l.permGlobalLimit(_label(cap)), ?hint].join(' · ');
    final helperText = helper.isEmpty ? null : helper;
    if (widget.loading) {
      return TRSelect<String>.loading(
        key: ValueKey(key),
        label: label,
        inlineValue: true,
        helperText: helperText,
        loadingLabel: l.demoLoading,
      );
    }
    return TRSelect<String>.controlled(
      key: ValueKey(key),
      label: label,
      inlineValue: true,
      helperText: helperText,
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
        if (!_locked && v != null && value != v) _edit(() => _set(key, v));
      },
    );
  }

  bool _immutable(PermissionGroup group) => group.key == 'skill:system:*' || group.key == 'skill:project:*';

  Widget _groupRow(PermissionGroup group) => _row(
    group.key,
    context.l10n.permGroup,
    _default(_rules),
    readOnly: _immutable(group),
    description: group.key == 'skill:system:*' ? context.l10n.permSystem : null,
  );

  Widget _itemRow(PermissionGroup group, PermissionItem item) => _row(
    item.key,
    item.label,
    _inherited(group, _rules, item),
    readOnly: item.readOnly,
    enabled: item.enabled,
    own: _own(group, item, _rules),
    cap: _cap(group, item, _rules),
    id: widget.skills || item.key.startsWith('service:') ? null : item.key,
    description: item.description,
  );

  /// What differs from the inherited default, or null when nothing does.
  Widget? _summary(PermissionGroup group) {
    final counts = <String, int>{};
    for (final item in group.items) {
      final own = _own(group, item, _rules);
      final value = _cap(group, item, _rules) ?? (own == null ? null : _limit(own, item.readOnly));
      if (value != null) counts[value] = (counts[value] ?? 0) + 1;
    }
    final rule = group.key == _root ? null : _rules[group.key];
    final parts = [
      if (rule != null)
        (value: rule, text: context.l10n.permGroupValue(_label(_limit(rule, _immutable(group))))),
      for (final value in ['deny', 'ask', 'auto'])
        if (counts[value] case final count?) (value: value, text: '${_label(value)} $count'),
    ];
    if (parts.isEmpty) return null;
    final danger = TextStyle(color: context.tinyrackTheme.dangerForeground);
    return Text.rich(
      TextSpan(
        children: [
          for (final (i, part) in parts.indexed) ...[
            if (i > 0) const TextSpan(text: ' · '),
            TextSpan(text: part.text, style: part.value == 'deny' ? danger : null),
          ],
        ],
      ),
    );
  }

  Widget _group(PermissionGroup group) {
    final l = context.l10n;
    if (widget.loading) return TRDisclosureRow.placeholder(label: Text(group.label));
    final id = group.key == _root ? '${group.key}:${group.label}' : group.key;
    final clearable = group.items.any(
      (i) => _rules.containsKey(i.key) || _rules.containsKey('read:${i.key}'),
    );
    return TRDisclosureRow(
      key: ValueKey('group:$id'),
      label: Text(group.label),
      summary: _summary(group),
      open: _expanded.contains(id),
      onOpenChange: (open) => setState(() => open ? _expanded.add(id) : _expanded.remove(id)),
      content: TRDividedRows(
        children: [
          if (group.key != _root) _groupRow(group),
          if (clearable)
            TRNavigationRow(
              label: Text(l.permClear),
              disclosure: false,
              onPressed: _locked
                  ? null
                  : () => _edit(() {
                      for (final item in group.items) {
                        _set(item.key, 'inherit');
                      }
                    }),
            ),
          for (final item in group.items) _itemRow(group, item),
        ],
      ),
    );
  }

  List<Widget> _overview() {
    final l = context.l10n;
    final exceptions = {
      for (final k in _rules.keys)
        if (_inScope(k) && k != _root) permissionKey(k),
    }.length;
    return [
      TRFlowColumn.related(
        children: [
          Semantics(container: true, child: AppText.support(_scope(l))),
          TRSettingsForm(
            children: [
              _row(_root, widget.service == null ? l.permDefault : l.policyServicePermission, _outer(_rules)),
            ],
          ),
          // Its own node, or it is read as part of the next heading.
          Semantics(
            container: true,
            child: AppText.support(
              widget.service != null
                  ? l.permNewServiceTools
                  : widget.skills
                  ? l.permNewSkills
                  : l.permNewTools,
            ),
          ),
        ],
      ),
      // One service has nothing to group: show its tools directly.
      if (widget.service != null)
        for (final g in widget.groups.where((g) => g.items.isNotEmpty))
          Section.list(title: g.label, children: [for (final i in g.items) _itemRow(g, i)])
      else
        Section.list(
          title: widget.skills ? l.settingsSkills : l.capsuleTools,
          children: [for (final g in widget.groups) _group(g)],
        ),
      if (exceptions > 0 && !widget.loading)
        TRSettingsGroup(
          children: [
            TRNavigationRow(
              label: Text(l.permClearAll),
              description: Text(l.policyExceptionCount(exceptions)),
              disclosure: false,
              onPressed: _locked
                  ? null
                  : () => _edit(() => _rules.removeWhere((k, _) => k != _root && _inScope(k))),
            ),
          ],
        ),
    ];
  }

  List<Widget> _results(Map<PermissionGroup, _Result> results, String filterLabel) {
    final l = context.l10n;
    if (results.isEmpty) {
      return [
        SettingsEmptyState.clearFilters(
          l.viewerNoMatches,
          description: l.searchClear,
          clear: () => _browse(filter: _Filter.all, clearSearch: true),
        ),
      ];
    }
    final count = results.values.fold(0, (n, r) => n + r.items.length + (r.group ? 1 : 0));
    // A snapshot of exact keys, never a wildcard.
    final targets = [
      for (final r in results.values)
        for (final i in r.items)
          if (i.enabled && !i.pattern) i,
    ];
    final byFilter = _filter != _Filter.all;
    return [
      TRFlowColumn.sections(
        children: [
          TRActionGroup(
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Semantics(
                container: true,
                liveRegion: true,
                child: AppText.label([if (byFilter) filterLabel, l.permResultCount(count)].join(' · ')),
              ),
              TRButton(
                appearance: AppAction.auxiliary,
                onPressed: _locked
                    ? null
                    : () => byFilter ? _browse(filter: _Filter.all) : _browse(clearSearch: true),
                child: Text(byFilter ? l.permClearFilter : l.filesClear),
              ),
            ],
          ),
          for (final MapEntry(key: g, value: r) in results.entries)
            Section.list(
              title: g.label,
              children: [if (r.group) _groupRow(g), for (final i in r.items) _itemRow(g, i)],
            ),
          if (targets.isNotEmpty) TRSettingsForm(children: [_bulk(targets)]),
        ],
      ),
    ];
  }

  Widget _bulk(List<PermissionItem> targets) => TRSelect<String>.controlled(
    key: const ValueKey('bulk'),
    label: context.l10n.permResults(targets.length),
    inlineValue: true,
    presentation: TRSelectPresentation.adaptive(context),
    enabled: !_locked,
    // A command: the rows above show the outcome.
    value: null,
    items: [
      TRSelectItem(value: 'inherit', label: context.l10n.policyUseDefault),
      for (final v in ['auto', 'ask', 'deny'])
        if (v != 'auto' || targets.any((i) => !i.readOnly)) TRSelectItem(value: v, label: _label(v)),
    ],
    onValueChange: (v) {
      if (_locked || v == null) return;
      _edit(() {
        for (final item in targets) {
          _set(item.key, _limit(v, item.readOnly));
        }
      });
    },
  );

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final query = _query;
    bool match(String text) => text.toLowerCase().contains(query);
    final counts = {for (final f in _Filter.values) f.name: 0};
    void count(_Filter f) => counts[f.name] = counts[f.name]! + 1;
    final results = <PermissionGroup, _Result>{};
    for (final g in widget.groups) {
      final whole = match(g.label) || match(g.key);
      final ruled = whole && g.key != _root && _rules.containsKey(g.key);
      if (ruled) count(_Filter.exceptions);
      final items = <PermissionItem>[];
      for (final i in g.items) {
        final found = whole || match(i.key) || match(i.label) || match(i.description ?? '');
        final filters = [
          if (found) ...[
            _Filter.all,
            _effective(g, i, _rules) == 'deny' ? _Filter.denied : _Filter.available,
            if (_own(g, i, _rules) != null) _Filter.exceptions,
          ],
        ];
        filters.forEach(count);
        if (filters.contains(_filter) || _kept.contains(i.key)) items.add(i);
      }
      final group =
          g.key != _root &&
          (_kept.contains(g.key) ||
              ruled && _filter == _Filter.exceptions ||
              whole && g.items.isEmpty && _filter == _Filter.all);
      if (items.isNotEmpty || group) results[g] = (group: group, items: items);
    }
    final labels = {
      _Filter.all.name: l.permAll,
      _Filter.available.name: l.permAvailable,
      _Filter.denied.name: widget.skills ? l.permOff : l.permDenied,
      _Filter.exceptions.name: l.permExceptions,
    };
    return PopScope<void>(
      canPop: !saving && !_unsaved,
      onPopInvokedWithResult: (didPop, _) async {
        if (didPop || saving) return;
        if (await confirmDiscard(context) && context.mounted) Navigator.pop(context);
      },
      child: SettingsPage(
        leading: const SettingsUp(),
        heading: SettingsHeading.secondary(widget.skills ? l.permSkills : l.permTools, readingColumn: true),
        pattern: widget.save == null
            ? const Detail()
            : Editing(label: l.commonSave, busy: saving, save: widget.loading || !_changed ? null : _save),
        tools: BrowseTools(
          controller: _search,
          placeholder: widget.skills ? l.permSearchSkills : l.permSearchTools,
          searching: _searching,
          toggle: () => setState(() => _searching = !_searching),
          changed: (_) => _browse(),
          filter: BrowseTools.choices(
            label: l.mcpFilter,
            items: labels,
            counts: counts,
            value: _filter.name,
            change: (v) => _browse(filter: _Filter.values.byName(v ?? _Filter.all.name)),
            enabled: !_locked,
          ),
        ),
        children: [
          if (_error case final message?) SettingsErrorState(message, key: _errorKey),
          if (_filtered && !widget.loading) ..._results(results, labels[_filter.name]!) else ..._overview(),
        ],
      ),
    );
  }
}
