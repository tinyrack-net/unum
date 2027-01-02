Map<String, dynamic> demoAgentPreview() {
  const blocks = [
    {'id': 'base', 'text': 'You are Unum, the personal AI agent. Answer in the user\'s language.'},
    {
      'id': 'tools',
      'text': '\nDiscover available tools with tool_search. Call tool_execute using the exact tool name.',
    },
    {
      'id': 'agent',
      'text': '\n\n## Current agent\nName: Unum\nRole: General-purpose agent for everyday tasks.\nInstruction source: global\n',
    },
    {
      'id': 'skills',
      'text': '\nEnabled skills:\n- files: Files, attachment IDs and supported operations. [Read]',
    },
    {
      'id': 'instructions',
      'text': '\n\n## Custom instructions\nKeep answers short. Explain unfamiliar terms.',
    },
  ];
  return {
    'prompt': blocks.map((b) => b['text']).join(),
    'blocks': blocks,
    'tokens': 682,
    'tools': [
      for (final (name, desc, arg, direct, code) in [
        ('file_read', 'Read a shared file by ID.', 'id', true, true),
        ('skill_read', 'Read an enabled skill.', 'name', true, true),
        ('tool_search', 'Find tools by name or purpose.', 'query', true, false),
        ('tool_execute', 'Call a catalog tool by its exact name.', 'name', true, false),
        ('notes_search', 'Find notes by keyword.', 'query', false, true),
        ('runtime_run', 'Run JavaScript with available tools.', 'code', false, false),
      ])
        {
          'name': name,
          'description': desc,
          'parameters': {
            'type': 'object',
            'properties': {
              arg: {'type': 'string'},
            },
          },
          'direct': direct,
          'code': code,
        },
    ],
    'skills': [
      {
        'name': 'files',
        'source': 'system',
        'description': 'Files, attachment IDs and supported operations.',
        'body': 'Use file_read with a file ID to read an attachment.',
      },
    ],
    'bindings': ['tools.call', 'tools.search', 'files.read', 'files.readText'],
    'excluded': [
      for (final name in ['env_exec', 'file_send', 'browser_click', 'browser_type'])
        {'name': name, 'reason': 'policy'},
      {'name': 'goal_update', 'reason': 'context'},
      {'name': 'device_location', 'reason': 'disabled'},
    ],
  };
}
