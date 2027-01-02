part of '../core_client.dart';

class AgentProfile {
  const AgentProfile({
    required this.id,
    required this.name,
    this.description = '',
    this.instructions = '',
    this.model,
    this.allowSubagent = false,
    this.permissions = const {},
    this.agentEdit = false,
    this.enabled = true,
    this.inheritInstructions,
  });
  static const limit = 16000;
  final String id, name, description, instructions;
  final ModelSelection? model;
  final bool allowSubagent, agentEdit, enabled;

  /// Null when the server predates global instructions, which rejects the field.
  final bool? inheritInstructions;
  final Map<String, String> permissions;

  AgentProfile.fromJson(Map j)
    : id = j['id'] as String,
      name = j['name'] as String,
      description = j['description'] as String,
      instructions = j['instructions'] as String,
      model = j['model'] == null
          ? null
          : ModelSelection(
              j['model']['provider'] as String,
              j['model']['model'] as String,
              effort: j['model']['effort'] as String?,
            ),
      allowSubagent = j['allow_subagent'] as bool,
      permissions = Map<String, String>.from(j['permissions'] as Map),
      agentEdit = j['agent_edit'] as bool? ?? false,
      inheritInstructions = j['inherit_instructions'] as bool?,
      enabled = j['enabled'] as bool;

  AgentProfile withPermissions(Map<String, String> permissions) => AgentProfile(
    id: id,
    name: name,
    description: description,
    instructions: instructions,
    model: model,
    allowSubagent: allowSubagent,
    permissions: permissions,
    agentEdit: agentEdit,
    enabled: enabled,
    inheritInstructions: inheritInstructions,
  );

  Map<String, dynamic> toJson() => {
    'id': id, 'name': name, 'description': description, 'instructions': instructions,
    // Profile pins are not conversation routes.
    'model': model == null
        ? null
        : {'provider': model!.provider, 'model': model!.model, 'effort': ?model!.effort},
    'allow_subagent': allowSubagent, 'permissions': permissions, 'agent_edit': agentEdit, 'enabled': enabled,
    'inherit_instructions': ?inheritInstructions,
  };
}

enum QueueMode {
  all('all'),
  oneAtATime('one-at-a-time');

  const QueueMode(this.wire);
  final String wire;
  static QueueMode parse(String value) => values.singleWhere((mode) => mode.wire == value);
}

enum SendMode {
  steer('steer'),
  followUp('follow-up'),
  interrupt('interrupt');

  const SendMode(this.wire);
  final String wire;
}

enum ChatSetting { defaultSendMode, steeringMode, followUpMode }

class ChatSettings {
  ChatSettings.fromJson(Map json)
    : defaultSendMode = SendMode.values.singleWhere((mode) => mode.wire == json['defaultSendMode']),
      steeringMode = QueueMode.parse(json['steeringMode']),
      followUpMode = QueueMode.parse(json['followUpMode']);
  final SendMode defaultSendMode;
  final QueueMode steeringMode, followUpMode;
}

/// The text shared by every agent that inherits.
class GlobalInstructions {
  const GlobalInstructions({this.content = '', this.agentEdit = false});
  GlobalInstructions.fromJson(Map j)
    : content = j['content'] as String,
      agentEdit = j['agent_edit'] as bool? ?? false;
  final String content;
  final bool agentEdit;

  /// The global text has no switch; the server always keeps it on.
  Map<String, dynamic> toJson() => {'enabled': true, 'content': content, 'agent_edit': agentEdit};
}

class AgentPreview {
  AgentPreview.fromJson(Map<String, dynamic> j)
    : prompt = j['prompt'] as String,
      blocks = [for (final b in j['blocks'] as List) AgentPreviewBlock.fromJson(b as Map)],
      tools = [for (final t in j['tools'] as List) AgentPreviewTool.fromJson(t as Map)],
      skills = [for (final s in j['skills'] as List) AgentPreviewSkill.fromJson(s as Map)],
      bindings = List<String>.from(j['bindings'] as List),
      excluded = [for (final e in j['excluded'] as List) AgentPreviewExcluded.fromJson(e as Map)],
      tokens = j['tokens'] as int?;
  final String prompt;
  final List<AgentPreviewBlock> blocks;
  final List<AgentPreviewTool> tools;
  final List<AgentPreviewSkill> skills;
  final List<String> bindings;
  final List<AgentPreviewExcluded> excluded;
  final int? tokens;
}

class AgentPreviewBlock {
  AgentPreviewBlock.fromJson(Map j) : id = j['id'] as String, text = j['text'] as String;
  final String id, text;
}

class AgentPreviewTool {
  AgentPreviewTool.fromJson(Map j)
    : name = j['name'] as String,
      description = j['description'] as String,
      parameters = j['parameters'] as Map<String, dynamic>,
      direct = j['direct'] as bool,
      code = j['code'] as bool;
  final String name, description;
  final Map<String, dynamic> parameters;
  final bool direct, code;
}

class AgentPreviewSkill {
  AgentPreviewSkill.fromJson(Map j)
    : name = j['name'] as String,
      description = j['description'] as String,
      body = j['body'] as String,
      source = j['source'] as String;
  final String name, description, body, source;
}

class AgentPreviewExcluded {
  AgentPreviewExcluded.fromJson(Map j) : name = j['name'] as String, reason = j['reason'] as String;
  final String name, reason;
}

class AgentProfiles {
  const AgentProfiles({
    required this.revision,
    required this.defaultId,
    required this.agents,
    this.globalInstructions,
  });
  AgentProfiles.fromJson(Map j)
    : revision = j['revision'] as int,
      defaultId = j['default_id'] as String,
      globalInstructions = j['global_instructions'] == null
          ? null
          : GlobalInstructions.fromJson(j['global_instructions'] as Map),
      agents = [for (final a in j['agents'] as List) AgentProfile.fromJson(a as Map)];
  final int revision;
  final String defaultId;
  final List<AgentProfile> agents;

  /// Null when the server predates global instructions, which rejects the field.
  final GlobalInstructions? globalInstructions;

  AgentProfiles change({
    String? defaultId,
    List<AgentProfile>? agents,
    GlobalInstructions? globalInstructions,
  }) => AgentProfiles(
    revision: revision,
    defaultId: defaultId ?? this.defaultId,
    agents: agents ?? this.agents,
    globalInstructions: globalInstructions ?? this.globalInstructions,
  );

  Map<String, dynamic> toJson() => {
    'revision': revision,
    'default_id': defaultId,
    'global_instructions': ?globalInstructions?.toJson(),
    'agents': [for (final a in agents) a.toJson()],
  };
}

/// One text Unum inserts into the system prompt of every agent. The server owns
/// built-in blocks and their defaults; newer servers may add ids and kinds.
class PromptBlock {
  const PromptBlock({
    required this.id,
    required this.kind,
    this.name,
    this.enabled = true,
    this.content = '',
    this.defaultContent,
    this.defaultChanged = false,
    this.variables = const [],
  });
  static const contentLimit = 32768, nameLimit = 128, customLimit = 64;

  PromptBlock.fromJson(Map j)
    : id = j['id'] as String,
      kind = j['kind'] as String,
      name = j['name'] as String?,
      enabled = j['enabled'] as bool,
      content = j['content'] as String,
      defaultContent = j['default_content'] as String?,
      defaultChanged = j['default_changed'] as bool? ?? false,
      variables = List<String>.from(j['variables'] as List? ?? const []);

  final String id, kind, content;
  final String? name, defaultContent;
  final bool enabled, defaultChanged;
  final List<String> variables;

  bool get custom => kind == 'custom';
  bool get edited => !custom && content != defaultContent;

  PromptBlock change({String? name, bool? enabled, String? content}) => PromptBlock(
    id: id,
    kind: kind,
    name: name ?? this.name,
    enabled: enabled ?? this.enabled,
    content: content ?? this.content,
    defaultContent: defaultContent,
    defaultChanged: defaultChanged,
    variables: variables,
  );

  PromptBlock get restored => custom ? this : change(enabled: true, content: defaultContent);

  /// Null keeps following the built-in default as it changes between releases.
  Map<String, dynamic> toJson() => {
    'id': id,
    'enabled': enabled,
    'name': custom ? name : null,
    'content': custom || edited ? content : null,
  };
}

/// A text Unum sends in one situation. Read-only: a PUT never contains it.
class PromptReference {
  PromptReference.fromJson(Map j) : id = j['id'] as String, content = j['content'] as String;
  final String id, content;
}

class PromptReferenceGroup {
  PromptReferenceGroup.fromJson(Map j)
    : id = j['id'] as String,
      prompts = [for (final p in j['prompts'] as List) PromptReference.fromJson(p as Map)];
  final String id;
  final List<PromptReference> prompts;
}

/// Array order is insertion order for blocks and display order for references.
class PromptBlocks {
  const PromptBlocks({required this.revision, required this.blocks, this.references = const []});
  PromptBlocks.fromJson(Map j)
    : revision = j['revision'] as int,
      blocks = [for (final b in j['blocks'] as List) PromptBlock.fromJson(b as Map)],
      references = [
        for (final g in j['references'] as List? ?? const []) PromptReferenceGroup.fromJson(g as Map),
      ];
  final int revision;
  final List<PromptBlock> blocks;
  final List<PromptReferenceGroup> references;
  Map<String, dynamic> toJson() => {
    'revision': revision,
    'blocks': [for (final b in blocks) b.toJson()],
  };
}
