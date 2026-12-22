part of 'capsules_page.dart';

Future<void> createCapsule(BuildContext context, AppSession session) async {
  final l = context.l10n;
  final config = session.config;
  if (config == null) return;
  var input = '';
  final request = await showTRDialog<String>(
    context: context,
    builder: (c) => StatefulBuilder(
      builder: (c, update) => TRDialog(
        title: Text(l.capsuleCreate),
        content: TRSettingsForm(
          children: [
            TRText(l.capsuleCreatePrompt),
            TRTextarea(
              autofocus: true,
              minLines: 4,
              placeholder: l.capsuleCreateHint,
              onChanged: (value) => update(() => input = value.trim()),
            ),
          ],
        ),
        actions: _actions(
          c,
          l.commonCancel,
          TRButton(
            intent: TRIntent.primary,
            onPressed: input.isEmpty ? null : () => Navigator.pop(c, input),
            child: Text(l.capsuleStartChat),
          ),
        ),
      ),
    ),
  );
  if (request == null || !context.mounted || !identical(config, session.config)) return;

  // Use a separate new-chat socket so neither the current project's composer
  // nor the global draft (including pending attachments) participates in this send.
  final chat = ChatConnection(config);
  const timeout = Duration(seconds: 30);
  final accepted = Completer<ConversationSummary>();
  ConversationSummary? created;
  var sent = false;
  StreamSubscription<CoreEvent>? subscription;
  try {
    await chat.connect().timeout(timeout);
    if (!context.mounted || !identical(config, session.config)) return;
    subscription = chat.events.listen((event) {
      if (accepted.isCompleted || !context.mounted || !identical(config, session.config)) return;
      if (event is CoreError) {
        accepted.completeError(event);
      } else if (event is Opened && event.id == null && !sent) {
        sent = true;
        chat.send(l.capsuleCreationMessage(request));
      } else if (event is Created) {
        created = event.conversation;
        session.addConversation(event.conversation);
      } else if (created != null && (event is TurnActivity || event is AssistantStart || event is TurnDone)) {
        // Created precedes turn validation. Wait for acceptance or a rejection.
        accepted.complete(created);
      }
    });
    chat.open(null, requestId: 1);
    final conversation = await accepted.future.timeout(timeout);
    if (!context.mounted || !identical(config, session.config)) return;
    afterOverlayPop(Navigator.of(context, rootNavigator: true), () {
      if (context.mounted && identical(config, session.config)) {
        context.go(Routes.conversation(conversation.id));
      }
    });
  } catch (error) {
    if (!context.mounted || !identical(config, session.config)) return;
    TRToast.show(
      context,
      message: error is CoreError ? error.message : l.authConnectionFailed,
      variant: TRStatusVariant.danger,
    );
  } finally {
    unawaited(subscription?.cancel());
    unawaited(chat.close());
  }
}
