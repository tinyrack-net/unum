part of 'capsules_page.dart';

Future<void> createCapsule(BuildContext context, AppSession session) async {
  final config = session.config;
  if (config == null) return;
  final id = await showAdaptiveEditor<String>(
    context: context,
    builder: (_) => _CapsuleRequest(session: session),
  );
  if (id == null || !context.mounted || !identical(config, session.config)) return;
  afterOverlayPop(Navigator.of(context, rootNavigator: true), () {
    if (context.mounted && identical(config, session.config)) context.go(Routes.conversation(id));
  });
}

/// The request stays in the open editor until a chat accepts it.
class _CapsuleRequest extends StatefulWidget {
  const _CapsuleRequest({required this.session});
  final AppSession session;
  @override
  State<_CapsuleRequest> createState() => _CapsuleRequestState();
}

class _CapsuleRequestState extends State<_CapsuleRequest> with CommandLane {
  final _input = TextEditingController();
  final _focus = FocusNode();

  @override
  void dispose() {
    _input.dispose();
    _focus.dispose();
    super.dispose();
  }

  bool get _ready => !commandBusy && _input.text.trim().isNotEmpty && _input.value.composing.isCollapsed;

  void _example(String text) {
    if (commandBusy || _input.text.isNotEmpty) return;
    _input.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _focus.requestFocus();
  }

  String? _error;

  Future<void> _start() async {
    if (!_ready) return;
    await runCommand(() async {
      final l = context.l10n;
      try {
        final chat = await _send(l.capsuleCreationMessage(_input.text.trim()));
        if (mounted) Navigator.pop(context, chat?.id);
      } catch (error) {
        if (mounted) _error = error is CoreError ? l.serverError(error.message) : l.authConnectionFailed;
      }
    }, onStart: () => _error = null);
  }

  /// Null when the account changed meanwhile; nothing may be opened then.
  Future<ConversationSummary?> _send(String request) async {
    final session = widget.session;
    final config = session.config!;
    bool current() => mounted && identical(config, session.config);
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
      if (!current()) return null;
      subscription = chat.events.listen((event) {
        if (accepted.isCompleted || !current()) return;
        if (event is CoreError) {
          accepted.completeError(event);
        } else if (event is Opened && event.id == null && !sent) {
          sent = true;
          chat.send(request);
        } else if (event is Created) {
          created = event.conversation;
          session.addConversation(event.conversation);
        } else if (created != null &&
            (event is TurnActivity || event is AssistantStart || event is TurnDone)) {
          // Created precedes turn validation. Wait for acceptance or a rejection.
          accepted.complete(created);
        }
      });
      chat.open(null, requestId: 1);
      final conversation = await accepted.future.timeout(timeout);
      return current() ? conversation : null;
    } finally {
      unawaited(subscription?.cancel());
      unawaited(chat.close());
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: _input,
      builder: (context, value, _) => AppEditor(
        changed: value.text.isNotEmpty,
        busy: commandBusy,
        title: Text(l.capsuleCreate),
        content: TRSettingsForm(
          children: [
            AppText.support(l.capsuleLibraryChatHint),
            TRTextarea(
              label: l.capsuleCreatePrompt,
              controller: _input,
              focusNode: _focus,
              enabled: !commandBusy,
              autofocus: true,
              minLines: 4,
              placeholder: l.capsuleCreateHint,
              errorText: _error,
              onChanged: (_) {
                if (_error != null) setState(() => _error = null);
              },
            ),
            Wrap(
              spacing: AppGap.of(context).inline,
              runSpacing: AppGap.of(context).inline,
              children: [
                for (final (title, example) in [
                  (l.capsuleLibraryTimer, l.capsuleLibraryTimerExample),
                  (l.capsuleLibraryExpenses, l.capsuleLibraryExpensesExample),
                ])
                  TRButton(
                    appearance: AppAction.auxiliary,
                    onPressed: commandBusy || value.text.isNotEmpty ? null : () => _example(example),
                    child: Text(title),
                  ),
              ],
            ),
          ],
        ),
        primaryAction: TRButton(
          intent: AppAction.commit,
          loading: commandBusy,
          onPressed: _ready ? _start : null,
          child: Text(l.capsuleStartChat),
        ),
      ),
    );
  }
}
