import 'package:unum_app/src/l10n/localization.dart';

import '../core_client.dart';

extension SlashCommand on ChatCommand {
  String get label => '/$name';
  String get description => switch (this) {
    ChatCommand.compact => currentMessages.commandCompact,
    ChatCommand.resume => currentMessages.commandResume,
    ChatCommand.goal => currentMessages.commandGoal,
    ChatCommand.help => currentMessages.commandHelp,
  };
}

List<ChatCommand> suggestions(String input) =>
    input.startsWith('/') ? ChatCommand.values.where((c) => c.label.startsWith(input)).toList() : const [];

// Paths such as /home/dev and escaped //commands are ordinary messages.
({ChatCommand? command, String args})? parseCommand(String input) {
  final match = RegExp(r'^/([a-zA-Z][\w-]*)(?:\s+([\s\S]*))?$').firstMatch(input);
  if (match == null) return null;
  final command = ChatCommand.values.where((c) => c.name == match[1]).firstOrNull;
  return (command: command, args: match[2] ?? '');
}
