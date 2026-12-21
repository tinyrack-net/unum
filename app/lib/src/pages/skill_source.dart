import 'dart:convert';

import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';
import 'package:yaml/yaml.dart';

import '../editor.dart' show confirmDiscard;
import '../l10n/localization.dart';
import '../settings_framework.dart' show SaveBindings;

class SkillSource {
  const SkillSource({
    required this.name,
    required this.description,
    required this.metadata,
    required this.body,
  });
  final String name, description, metadata, body;

  // JSON strings are YAML double-quoted scalars. Escape YAML's additional
  // line breaks too, so they don't fold to spaces on import.
  static String _quote(String text) =>
      jsonEncode(text).replaceAll('\u2028', r'\u2028').replaceAll('\u2029', r'\u2029');

  String encode() {
    final fields = ['name: ${_quote(name)}', 'description: ${_quote(description)}'];
    var front = fields.join('\n');
    if (metadata.isNotEmpty) {
      final map = _mapping(metadata);
      if (map.containsKey('name') ||
          map.containsKey('description') ||
          metadata.split('\n').any((line) => line.trimRight() == '---')) {
        throw const FormatException();
      }
      if (map.style == CollectionStyle.FLOW) {
        final start = map.span.start.offset + 1;
        front = metadata.replaceRange(start, start, '${fields.join(', ')}${map.isEmpty ? '' : ', '}');
      } else {
        front = '$front\n$metadata';
      }
      _mapping(front);
    }
    if (!front.endsWith('\n')) front += '\n';
    return '---\n$front---\n\n$body';
  }

  static YamlMap _mapping(String input) {
    try {
      final node = loadYamlNode(input);
      if (node is! YamlMap) throw const FormatException();
      // An alias points back to the anchor's span, not to the alias text.
      // Never splice such a tree or expand shared nodes recursively.
      final seen = Set<YamlNode>.identity();
      void check(YamlNode node) {
        final start = node.span.start.offset;
        if (!seen.add(node) || (start < input.length && '!&'.contains(input[start]))) {
          throw const FormatException();
        }
        if (node is YamlMap) {
          for (final entry in node.nodes.entries) {
            check(entry.key as YamlNode);
            check(entry.value);
          }
        } else if (node is YamlList) {
          node.nodes.forEach(check);
        }
      }

      check(node);
      return node;
    } on StackOverflowError {
      throw const FormatException();
    }
  }

  factory SkillSource.parse(String text) {
    text = text.replaceFirst(RegExp(r'^\uFEFF+'), '');
    final first = text.indexOf('\n');
    if (first < 0 || text.substring(0, first).trimRight() != '---') throw const FormatException();
    var end = first + 1;
    while (true) {
      final next = text.indexOf('\n', end);
      if (text.substring(end, next < 0 ? null : next).trimRight() == '---') break;
      if (next < 0) throw const FormatException();
      end = next + 1;
    }
    if (end - first > 2 * 65536) throw const FormatException();
    final front = text.substring(first + 1, end);
    final closing = text.indexOf('\n', end);
    final body = closing < 0 ? '' : text.substring(closing + 1).replaceFirst(RegExp(r'^\r?\n'), '');
    final map = _mapping(front);
    final name = map['name'];
    final description = map['description'];
    if (name is! String ||
        description is! String ||
        !RegExp(r'^[a-z0-9][a-z0-9-]{0,63}$').hasMatch(name.trim()) ||
        name.trim().endsWith('-') ||
        description.trim().isEmpty ||
        description.trim().runes.length > 1024) {
      throw const FormatException();
    }
    final metadata = _extras(front, map);
    final control = RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f-\x9f]');
    if ([description, body, metadata].any(control.hasMatch) ||
        utf8.encode(body).length > 65536 ||
        utf8.encode(metadata).length > 65536) {
      throw const FormatException();
    }
    return SkillSource(name: name, description: description, metadata: metadata, body: body);
  }

  // Remove only the two scalar entries, never convert arbitrary YAML to JSON.
  static String _extras(String front, YamlMap map) {
    final flow = map.style == CollectionStyle.FLOW;
    var result = front;
    for (final entry in map.nodes.entries.toList().reversed) {
      final key = entry.key as YamlNode;
      if (key.value != 'name' && key.value != 'description') continue;
      final start = key.span.start.offset;
      var end = entry.value.span.end.offset;
      if (flow) {
        final comma = RegExp(r'\s*, ?').matchAsPrefix(result, end);
        if (comma != null) end = comma.end;
      } else {
        if (key.span.start.column != 0) throw const FormatException();
        if (end < front.length && front[end - 1] != '\n') {
          final newline = front.indexOf('\n', end);
          final rest = front.substring(end, newline).trimLeft();
          if (rest.isEmpty) {
            end = newline + 1;
          } else if (!rest.startsWith('#')) {
            throw const FormatException();
          }
        }
      }
      result = result.replaceRange(start, end, '');
    }
    if (result.trim().isEmpty) return '';
    if (map.length == 2 && !flow) result += '{}\n'; // Preserve standalone comments.
    final extras = _mapping(result);
    if (extras.length != map.length - 2 || extras.containsKey('name') || extras.containsKey('description')) {
      throw const FormatException();
    }
    return result;
  }
}

Future<SkillSource?> editSkillSource(BuildContext context, SkillSource source) => Navigator.of(
  context,
  rootNavigator: true,
).push(MaterialPageRoute<SkillSource>(fullscreenDialog: true, builder: (_) => _SourceEditor(source)));

class _SourceEditor extends StatefulWidget {
  const _SourceEditor(this.source);
  final SkillSource source;
  @override
  State<_SourceEditor> createState() => _SourceEditorState();
}

class _SourceEditorState extends State<_SourceEditor> {
  final controller = TextEditingController();
  String? original;
  bool invalid = false;
  bool confirming = false;

  @override
  void initState() {
    super.initState();
    try {
      controller.text = original = widget.source.encode();
    } on FormatException {
      invalid = true;
      controller.text = widget.source.metadata;
    }
  }

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  void apply() {
    if (original == null) return;
    try {
      var parsed = SkillSource.parse(controller.text);
      // The separator newline belongs to the envelope, not necessarily to
      // the stored metadata. Avoid dirtying a draft on a body-only edit.
      if (parsed.metadata == '${widget.source.metadata}\n') {
        parsed = SkillSource(
          name: parsed.name,
          description: parsed.description,
          metadata: widget.source.metadata,
          body: parsed.body,
        );
      }
      Navigator.pop(context, parsed);
    } on FormatException {
      setState(() => invalid = true);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return PopScope<SkillSource>(
      canPop: original == null || controller.text == original,
      onPopInvokedWithResult: (popped, _) async {
        if (popped || confirming) return;
        confirming = true;
        if (await confirmDiscard(context) && context.mounted) Navigator.pop(context);
        confirming = false;
      },
      child: TRSurface.page(
        child: SafeArea(
          child: SaveBindings(
            save: apply,
            child: Column(
              children: [
                TRPaneHeader(
                  leading: TRIconButton(
                    appearance: TRAppearance.ghost,
                    icon: const Icon(LucideIcons.arrowLeft),
                    label: l.commonBack,
                    onPressed: () => Navigator.maybePop(context),
                  ),
                  title: Text(l.skillsRaw),
                  paneActions: [
                    TRPaneAction(
                      label: l.skillsApply,
                      intent: TRIntent.primary,
                      onPressed: original == null ? null : apply,
                    ),
                  ],
                ),
                Expanded(
                  child: TRDocumentLayout(
                    page: true,
                    child: TRTextField(
                      controller: controller,
                      readOnly: original == null,
                      maxLines: null,
                      keyboardType: TextInputType.multiline,
                      errorText: invalid ? l.skillsBadYaml : null,
                      onChanged: (_) => setState(() => invalid = false),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
