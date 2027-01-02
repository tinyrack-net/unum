part of 'chat_page.dart';

/// One write at a time. Losing the connection never schedules another write:
/// resolve the reserved draft against the reopened transcript and queue.
class _ChatOutbox {
  ({ChatDraft draft, _UserItem item, String original, int turn})? sending;
  ({ChatDraft draft, QueuedMessage message, int turn})? adding;
  bool checkingAdd = false;

  bool get busy => sending != null || adding != null;

  bool _matches(UserItem user, String text, List<ChatAttachment> files) =>
      user.text == text &&
      user.attachments.length == files.length &&
      files.indexed.every((entry) => user.attachments[entry.$1].id == entry.$2.id);

  // A queued prompt can be applied after other pending messages.
  bool applied(Opened snapshot, ChatDraft current) {
    final pending = adding;
    if (!checkingAdd || pending == null || pending.draft != current) return false;
    final offset = pending.turn - snapshot.turnStart;
    final message = pending.message;
    return snapshot.items
        .whereType<UserItem>()
        .skip(offset < 0 ? 0 : offset)
        .any((user) => _matches(user, message.text, message.attachments));
  }

  // A direct send must match its exact turn, not a repeated prompt elsewhere.
  bool? accepted(Opened snapshot, ChatDraft current) {
    final pending = sending;
    if (pending == null) return null;
    // A same-socket route switch passed the send without an error.
    if (pending.draft != current) return true;
    final offset = pending.turn - snapshot.turnStart;
    final user = offset < 0 ? null : snapshot.items.whereType<UserItem>().skip(offset).firstOrNull;
    return user != null && _matches(user, pending.item.text, pending.item.files);
  }

  bool? queued(QueueChanged snapshot) {
    final pending = adding;
    if (pending == null) return null;
    if (snapshot.pending.any((item) => item.id == pending.message.id)) return true;
    return checkingAdd ? false : null;
  }

  ChatDraft? finishAdd(bool accepted) {
    final draft = adding?.draft;
    adding = null;
    checkingAdd = false;
    draft?.finish(accepted: accepted);
    return draft;
  }
}
