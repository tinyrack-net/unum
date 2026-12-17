import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import '../session.dart';
import '../widgets.dart';

/// Settings → Policy: per tool, whether the assistant runs it on its own,
/// asks first, or may not use it.
class PolicySettings extends StatefulWidget {
  const PolicySettings({required this.session, this.leading, super.key});

  final AppSession session;
  final Widget? leading;

  @override
  State<PolicySettings> createState() => _PolicySettingsState();
}

/// Tools shown with a readable name. Rules for other tools (MCP, prefixes)
/// are listed under "Other rules".
const _known = <(String, String, String)>[
  ('env_list', 'List environments', 'See which environments exist'),
  ('env_status', 'Check status', 'Health and resource use of an environment'),
  ('env_read_file', 'Read files', 'Read a file in an environment'),
  ('env_list_dir', 'List folders', 'List a directory in an environment'),
  ('env_exec', 'Run commands', 'Run shell commands in an environment'),
  ('env_write_file', 'Write files', 'Create or overwrite files in an environment'),
  ('env_snapshot', 'Save snapshots', 'Snapshot a sandbox before risky changes'),
  ('env_repair', 'Repair environments', 'Restart, roll back or rebuild an environment'),
  ('ask_user', 'Ask you questions', 'Show a choice in the chat'),
  ('request_credential', 'Request credentials', 'Ask you to sign in or enter a token'),
];

const _decisions = [
  TRSelectItem(value: 'auto', label: 'Run on its own'),
  TRSelectItem(value: 'ask', label: 'Ask first'),
  TRSelectItem(value: 'deny', label: 'Not allowed'),
];

class _PolicySettingsState extends State<PolicySettings> {
  late final CoreApi _api = widget.session.api;
  ToolPolicy? _policy;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _guard(Future<void> Function() f) async {
    try {
      await f();
    } on ApiException catch (e) {
      if (e.unauthorized) {
        await widget.session.unauthorized();
        return;
      }
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _load() => _guard(() async {
    final p = await _api.policy();
    if (mounted) setState(() => _policy = p);
  });

  /// Saves on every change; the next message uses it.
  Future<void> _set(String? tool, String decision) => _guard(() async {
    final p = _policy!;
    final next = ToolPolicy(
      rules: {...p.rules, ?tool: decision},
      defaultDecision: tool == null ? decision : p.defaultDecision,
    );
    setState(() => _policy = next);
    final saved = await _api.savePolicy(next);
    if (mounted) setState(() => _policy = saved);
  });

  String _decisionFor(ToolPolicy p, String tool) => p.rules[tool] ?? p.defaultDecision;

  /// [tool] null edits the default for tools without a rule.
  Widget _row(String? tool, String label, String description, ToolPolicy p) => Padding(
    padding: const EdgeInsets.symmetric(vertical: TRSpacing.medium),
    child: LayoutBuilder(
      builder: (context, c) {
        final text = Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          spacing: TRSpacing.extraSmall,
          children: [
            TRText(label),
            TRText(description, variant: TRTextVariant.bodySm, color: TRTextColor.muted),
          ],
        );
        final select = TRSelect<String>.controlled(
          items: _decisions,
          value: tool == null ? p.defaultDecision : _decisionFor(p, tool),
          width: TRMeasurements.measureMd,
          onValueChange: (v) => v == null ? null : _set(tool, v),
        );
        // Narrow panes stack the control under its label.
        return c.maxWidth < 480
            ? Column(
                // Stretch so a short label does not centre the stack.
                crossAxisAlignment: CrossAxisAlignment.stretch,
                spacing: TRSpacing.small,
                children: [
                  text,
                  Align(alignment: AlignmentDirectional.centerStart, child: select),
                ],
              )
            : Row(
                spacing: TRSpacing.large,
                children: [
                  Expanded(child: text),
                  select,
                ],
              );
      },
    ),
  );

  @override
  Widget build(BuildContext context) {
    final p = _policy;
    final known = _known.map((k) => k.$1).toSet();
    final others = p?.rules.entries.where((e) => !known.contains(e.key)).toList() ?? const [];
    return PageBody(
      header: TRPaneHeader(
        leading: widget.leading,
        title: const Text('Policy'),
        contentMaxWidth: pageMaxWidth,
      ),
      children: [
        const TRText(
          'Decide what the assistant may do on its own. "Ask first" shows an approval in the chat; '
          '"Not allowed" removes the tool. Only you can change this; the assistant cannot.',
          color: TRTextColor.muted,
        ),
        if (_error != null) ErrorAlert(_error!),
        if (p == null)
          const Center(child: TRSpinner())
        else ...[
          Section(
            title: 'Tools',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final (i, (tool, label, description)) in _known.indexed) ...[
                  if (i > 0) const TRSeparator(),
                  _row(tool, label, description, p),
                ],
              ],
            ),
          ),
          Section(
            title: 'Everything else',
            description: 'Tools added later, such as connected services.',
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                _row(null, 'Default', 'Any tool without its own rule', p),
                for (final e in others) ...[const TRSeparator(), _row(e.key, e.key, 'Custom rule', p)],
              ],
            ),
          ),
        ],
      ],
    );
  }
}
