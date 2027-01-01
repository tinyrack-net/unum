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

String permissionLabel(AppLocalizations l, String? value, {required bool skills}) => switch (value) {
  'auto' => skills ? l.permWrite : l.permAllow,
  'ask' => skills ? l.permRead : l.permAsk,
  'deny' => l.permDeny,
  'smart' => l.policySmart,
  _ => l.profileInherit,
};

String inheritedLabel(AppLocalizations l, String? value, {required bool skills}) {
  if (value == null || value == 'inherit') return l.profileInherit;
  return '${l.profileInherit} · ${permissionLabel(l, value, skills: skills)}';
}

enum PermissionScope {
  tools,
  skills,
  capsules;

  String title(AppLocalizations l) => switch (this) {
    tools => l.permTools,
    skills => l.permSkills,
    capsules => l.capsulePermissionTitle,
  };

  bool includes(String key) => switch (this) {
    tools => !key.startsWith('skill:') && !key.startsWith('capsule:'),
    skills => key.startsWith('skill:'),
    capsules => key.startsWith('capsule:'),
  };
}

class PermissionItem {
  const PermissionItem(
    this.key,
    this.label, {
    this.readOnly = false,
    this.enabled = true,
    this.reads = false,
    this.pattern = false,
    this.global,
    this.advertised,
    this.description,
  });
  final String key, label;

  /// [readOnly] caps the choice below Allow. [reads] marks a tool that
  /// a remembered read (`read:<key>`) still covers.
  final bool readOnly, enabled, reads;

  /// A stored wildcard outside the catalog. Bulk changes only touch exact keys.
  final bool pattern;

  final String? advertised;

  /// Fallback only when the profile has no matching rule.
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
    this.scope = PermissionScope.tools,
    this.profile = false,
    this.agentName,
    this.service,
    this.loading = false,
    required this.policy,
    required this.groups,
    required this.fallback,
    this.globalRules = const {},
    this.save,
    this.onDraft,
  }) : assert((save == null) != (onDraft == null));
  final AppSession session;

  /// The exit guard of the route this page covers.
  final SettingsDraft draft;

  /// Whether the covered page has unsaved edits. Leaving the route loses them
  /// too, while Back only leaves this page.
  final bool Function()? ownerDirty;
  final PermissionScope scope;
  bool get skills => scope == PermissionScope.skills;
  bool get capsules => scope == PermissionScope.capsules;
  final bool profile, loading;
  final String? agentName;

  /// Limits the editor to one service, e.g. `service:<id>:*`. Rules outside it
  /// stay in the document untouched.
  final String? service;
  final ToolPolicy policy;
  final List<PermissionGroup> groups;
  final String fallback;
  final Map<String, String> globalRules;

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
  late Map<String, String> _catalogRules;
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
    if (service == null) return widget.scope.includes(key);
    return permissionKey(key).startsWith(service.substring(0, service.length - 1));
  }

  String get _query => _search.text.trim().toLowerCase();
  bool get _filtered => _query.isNotEmpty || _filter != _Filter.all;
  bool get _changed => !mapEquals(_rules, _base.rules);

  @override
  void initState() {
    super.initState();
    _catalogRules = widget.policy.rules;
    protect(widget.session, widget.draft);
  }

  @override
  void didUpdateWidget(PermissionEditor oldWidget) {
    super.didUpdateWidget(oldWidget);
    // Never rebase a pending draft onto a newer revision without review.
    if (oldWidget.loading && !widget.loading ||
        !saving && !_changed && widget.policy.revision > _base.revision) {
      _catalogRules = widget.policy.rules;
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

  String _label(String value) => permissionLabel(context.l10n, value, skills: widget.skills);

  String _limit(String value, bool readOnly) => readOnly && value == 'auto' ? 'ask' : value;
  String get _defaultValue => widget.fallback == 'inherit' ? _base.mode : widget.fallback;

  // Preview removing this override, using unsaved changes in its parent rows.
  String _parent(String key) {
    final root = widget.skills ? 'skill:*' : '*';
    String? resolve(Map<String, String> rules) {
      if (key == root) return null;
      if (widget.skills) return rules[root];
      return inheritedToolRule(rules, key);
    }

    return resolve(_rules) ?? widget.globalRules[key] ?? resolve(widget.globalRules) ?? _defaultValue;
  }

  String _inherited(PermissionGroup group, Map<String, String> rules, PermissionItem item) {
    final key = item.key;
    if (widget.capsules) {
      final action = key.split(':').take(2).join(':');
      return (action == key ? null : rules[action]) ?? rules['*'] ?? item.global ?? _defaultValue;
    }
    if (widget.skills) return rules[group.key] ?? rules['skill:*'] ?? item.global ?? _defaultValue;
    final inherited = inheritedToolRule(rules, key, advertised: widget.profile ? item.advertised : null);
    if (inherited != null) return inherited;
    if (widget.profile && item.global != null) return item.global!;
    if (key == 'tool_search' || key == 'tool_execute') return 'auto';
    // A global catalog decision from an override is not the mode fallback.
    if (item.global != null &&
        !_catalogRules.containsKey(key) &&
        !_catalogRules.containsKey('read:$key') &&
        inheritedToolRule(_catalogRules, key) == null) {
      return item.global!;
    }
    return _defaultValue;
  }

  /// The item's own rule. Like the server, a remembered read yields to an exact
  /// rule and to a blocking rule, but takes precedence over the mode.
  String? _own(PermissionItem item, Map<String, String> rules) =>
      rules[item.key] ??
      (item.reads &&
              (!widget.profile ||
                  (item.global == 'ask' &&
                      inheritedToolRule(rules, item.key, advertised: item.advertised) == null)) &&
              rules['read:${item.key}'] == 'auto' &&
              inheritedToolRule(rules, item.key) != 'deny'
          ? 'auto'
          : null);

  String _effective(PermissionGroup group, PermissionItem item, Map<String, String> rules) =>
      !item.enabled ? 'deny' : _limit(_own(item, rules) ?? _inherited(group, rules, item), item.readOnly);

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
    String label, {
    bool readOnly = false,
    String? description,
    String? id,
    String? own,
    String? inherited,
    bool enabled = true,
  }) {
    final l = context.l10n;
    final value = enabled ? _limit(own ?? _rules[key] ?? 'inherit', readOnly) : 'deny';
    // Search by key still works. Expose the identifier in the open picker,
    // not as a permanent third line on each enabled row.
    final hint =
        widget.capsules ||
            !enabled ||
            readOnly ||
            (id != null && _query.isNotEmpty && id.toLowerCase().contains(_query))
        ? description ?? (widget.capsules ? null : id)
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
          label: inheritedLabel(l, _limit(inherited ?? _parent(key), readOnly), skills: widget.skills),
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
    context.l10n.policyModeLabel,
    readOnly: _immutable(group),
    description: group.key == 'skill:system:*' ? context.l10n.permSystem : null,
  );

  Widget _itemRow(PermissionGroup group, PermissionItem item) => _row(
    item.key,
    item.label,
    readOnly: item.readOnly,
    enabled: item.enabled,
    own: _own(item, _rules),
    inherited: _inherited(group, _rules, item),
    id: widget.skills || item.key.startsWith('service:') ? null : item.key,
    description: item.description,
  );

  /// Count explicit rules even when they match the current default.
  Widget? _summary(PermissionGroup group) {
    final counts = <String, int>{};
    for (final item in group.items) {
      final own = _own(item, _rules);
      final value = own == null ? null : _limit(own, item.readOnly);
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
          if (!widget.capsules && group.key != _root) _groupRow(group),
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
      if (widget.capsules) ...[
        TRFlowColumn.related(
          children: [
            AppText.support(_scope(l)),
            Section.list(
              title: widget.groups.first.label,
              children: [for (final i in widget.groups.first.items) _itemRow(widget.groups.first, i)],
            ),
            AppText.support(l.capsulePermissionHelp),
          ],
        ),
        if (widget.groups.length > 1)
          Section.list(
            title: l.capsulesInstalled,
            children: [for (final g in widget.groups.skip(1)) _group(g)],
          ),
      ] else ...[
        TRFlowColumn.related(
          children: [
            Semantics(container: true, child: AppText.support(_scope(l))),
            TRSettingsForm(children: [_row(_root, l.policyModeLabel)]),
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
      ],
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
      TRSelectItem(value: 'inherit', label: _label('inherit')),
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
            if (_own(i, _rules) != null) _Filter.exceptions,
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
      _Filter.denied.name: l.permDeny,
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
        heading: SettingsHeading.secondary(widget.scope.title(l), readingColumn: true),
        pattern: widget.save == null
            ? const Detail()
            : Editing(
                dirty: _changed,
                valid: !widget.loading,
                label: l.commonSave,
                busy: saving,
                save: widget.loading || !_changed ? null : _save,
              ),
        tools: BrowseTools(
          controller: _search,
          placeholder: widget.capsules
              ? l.capsuleSearch
              : widget.skills
              ? l.permSearchSkills
              : l.permSearchTools,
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
