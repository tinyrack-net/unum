import 'dart:convert';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../device/this_computer.dart';
import '../editor.dart';
import '../l10n/localization.dart';
import '../widgets.dart';

class LocalMcpSection extends StatefulWidget {
  const LocalMcpSection({required this.computer, required this.name, this.id, super.key});
  final ThisComputer computer;
  final String name;
  final String? id;
  @override
  State<LocalMcpSection> createState() => _LocalMcpSectionState();
}

class _LocalMcpSectionState extends State<LocalMcpSection> {
  String? pending, failure;
  Map<String, dynamic> get servers => widget.computer.localServers(widget.id);
  Future<void> edit({String? name, bool importing = false}) async {
    await showTREditor<bool>(
      context: context,
      builder: (_) => _Editor(target: widget, name: name, importing: importing),
    );
  }

  Future<void> update(String name, {bool? enabled, bool remove = false}) async {
    final l = context.l10n;
    if (remove) {
      final ok = await showTRAlertDialog<bool>(
        context: context,
        builder: (context) => TRAlertDialog(
          title: Text(l.commonDeletePrompt(name)),
          actions: [
            TRButton(
              appearance: TRAppearance.ghost,
              onPressed: () => Navigator.pop(context, false),
              child: Text(l.commonCancel),
            ),
            TRButton(
              intent: TRIntent.danger,
              onPressed: () => Navigator.pop(context, true),
              child: Text(l.commonDelete),
            ),
          ],
        ),
      );
      if (ok != true || !mounted) return;
    }
    final next = servers;
    if (remove) {
      next.remove(name);
    } else if (enabled != null) {
      next[name] = {...next[name] as Map<String, dynamic>, 'enabled': enabled};
    }
    setState(() {
      pending = name;
      failure = null;
    });
    try {
      await widget.computer.saveMcp(widget.id, next, refresh: name);
    } catch (_) {
      failure = name;
    } finally {
      if (mounted) setState(() => pending = null);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final tools = widget.computer.mcpTools(widget.id);
    return AbsorbPointer(
      absorbing: pending != null,
      child: Section(
        title: '${l.localMcp} · ${widget.name}',
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          spacing: TRSpacing.medium,
          children: [
            if (servers.isNotEmpty)
              TRSettingsGroup(
                children: [
                  for (final entry in servers.entries)
                    row(entry.key, entry.value['enabled'] != false, [
                      for (final tool in tools)
                        if (tool['server'] == entry.key) tool['name'] as String,
                    ]),
                ],
              ),
            if (failure != null) ErrorAlert(l.localMcpError),
            Wrap(
              spacing: TRSpacing.small,
              runSpacing: TRSpacing.small,
              children: [
                TRButton(onPressed: () => edit(), child: Text(l.mcpAddServer)),
                TRButton(
                  appearance: TRAppearance.ghost,
                  onPressed: () => edit(importing: true),
                  child: Text(l.localMcpImport),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  TRNavigationRow row(String name, bool enabled, List<String> tools) {
    final l = context.l10n;
    return TRNavigationRow.staticContent(
      label: Text(name),
      description: Text(
        enabled ? [l.mcpToolsHeading(tools.length.toString()), ...tools].join(' · ') : l.mcpOff,
      ),
      leading: const Icon(LucideIcons.plug),
      trailing: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (pending == name)
            const TRSpinner()
          else
            TRSwitch(
              checked: enabled,
              semanticLabel: l.commonUse(name),
              disabled: pending != null,
              onCheckedChange: (v) => update(name, enabled: v),
            ),
          TRMenu.icon(
            icon: const Icon(LucideIcons.ellipsis),
            label: l.commonOptions(name),
            menuChildren: [
              TRMenuItem(
                onPressed: () => edit(name: name),
                child: Text(l.commonEdit),
              ),
              if (enabled) TRMenuItem(onPressed: () => update(name), child: Text(l.mcpReloadTools)),
              TRMenuItem(onPressed: () => update(name, remove: true), child: Text(l.commonDelete)),
            ],
          ),
        ],
      ),
    );
  }
}

class _Editor extends StatefulWidget {
  const _Editor({required this.target, required this.name, required this.importing});
  final LocalMcpSection target;
  final String? name;
  final bool importing;
  @override
  State<_Editor> createState() => _EditorState();
}

class _EditorState extends State<_Editor> {
  late final target = widget.target;
  late final original = target.computer.localServers(target.id);
  late final Map config = original[widget.name] ?? {};
  late final initialHttp = config['url'] != null;
  late bool http = initialHttp;
  bool reveal = false, busy = false, failed = false;
  late final fields = <String, String>{
    'name': widget.name ?? '',
    'command': config['command'] ?? '',
    'url': config['url'] ?? '',
    'args': jsonEncode(config['args'] ?? []),
    'env': jsonEncode(config['env'] ?? {}),
    'cwd': config['cwd'] ?? '',
    'json': '',
  };
  late final inputs = fields.map((k, v) => MapEntry(k, TextEditingController(text: v)));
  String value(String key) => inputs[key]!.text.trim();
  @override
  void dispose() {
    for (final c in inputs.values) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> save() async {
    if (busy) return;
    setState(() {
      busy = true;
      failed = false;
    });
    try {
      final next = {...original};
      final name = value('name');
      if (widget.importing) {
        final data = jsonDecode(value('json')) as Map;
        if (data.length != 1 || data['mcpServers'] is! Map<String, dynamic>) throw const FormatException();
        next.addAll(data['mcpServers']);
      } else {
        if (name.isEmpty ||
            (widget.name != name && next.containsKey(name)) ||
            value(http ? 'url' : 'command').isEmpty) {
          throw const FormatException();
        }
        next.remove(widget.name);
        next[name] = {
          'enabled': config['enabled'] != false,
          if (http)
            'url': value('url')
          else ...{
            'command': value('command'),
            'args': List<String>.from(jsonDecode(value('args'))),
            'env': Map<String, String>.from(jsonDecode(value('env'))),
            if (value('cwd').isNotEmpty) 'cwd': value('cwd'),
          },
        };
      }
      await target.computer.saveMcp(target.id, next, refresh: widget.importing ? null : name);
      if (mounted) Navigator.pop(context, true);
    } catch (_) {
      if (mounted) {
        setState(() {
          busy = false;
          failed = true;
        });
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    Widget field(String key, String title, {bool sensitive = false, String? hint}) => TRTextField(
      label: title,
      controller: inputs[key],
      obscureText: sensitive && !reveal,
      maxLines: 1,
      helperText: hint,
    );
    return AppEditor(
      title: Text('${widget.importing ? l.localMcpImport : widget.name ?? l.mcpAddServer} · ${target.name}'),
      fields: {for (final e in inputs.entries) e.value: fields[e.key]!},
      busy: busy,
      changed: http != initialHttp,
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        spacing: TRSpacing.large,
        children: [
          TRText(l.localMcpHint, variant: TRTextVariant.bodySm),
          if (widget.importing) ...[
            TRText(l.localMcpMerge),
            TRSettingsForm(children: [TRTextarea(controller: inputs['json'], minLines: 6)]),
          ] else ...[
            TRSettingsForm(
              children: [
                field('name', l.commonName),
                if (target.id == null)
                  TRSelect<String>.controlled(
                    label: l.localMcpTransport,
                    width: double.infinity,
                    presentation: TRSelectPresentation.adaptive(context),
                    value: http ? 'http' : 'stdio',
                    items: const [
                      TRSelectItem(value: 'stdio', label: 'stdio'),
                      TRSelectItem(value: 'http', label: 'Streamable HTTP'),
                    ],
                    onValueChange: (v) => setState(() => http = v == 'http'),
                  ),
                if (http)
                  field('url', l.mcpServerURL, sensitive: initialHttp)
                else ...[
                  field('command', l.localMcpCommand),
                  field('args', l.localMcpArgs, sensitive: widget.name != null),
                  field('cwd', l.localMcpCwd),
                  field('env', l.localMcpEnv, sensitive: true, hint: r'{"TOKEN":"${env:MY_TOKEN}"}'),
                ],
                TRNavigationRow.toggle(
                  label: Text(l.localMcpReveal),
                  checked: reveal,
                  onChanged: busy ? null : (v) => setState(() => reveal = v),
                ),
              ],
            ),
          ],
          if (failed) ErrorAlert(l.localMcpError),
        ],
      ),
      primaryAction: TRButton(
        intent: TRIntent.primary,
        loading: busy,
        onPressed: busy ? null : save,
        child: Text(l.localMcpSave),
      ),
    );
  }
}
