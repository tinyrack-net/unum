part of 'request_card.dart';

String _questionsTitle(AppLocalizations l, List<Question> questions) =>
    questions.length == 1 ? questions.single.question : l.requestQuestions(questions.length);

String _answerLabel(AppLocalizations l, Question q, QuestionAnswer answer) {
  final parts = [
    for (final i in answer.selected)
      if (i >= 0 && i < q.options.length) q.options[i],
    if (answer.other case final text? when text.isNotEmpty) text,
  ];
  return parts.isEmpty ? l.requestSkipped : parts.join(', ');
}

/// Plain text for read-only transcripts and single answers.
String _repliedLabel(AppLocalizations l, List<Question> questions, RequestState state) {
  if (state is! RequestReplied || state.answers.length != questions.length) return _resolved(l, state);
  return [for (final (i, q) in questions.indexed) _answerLabel(l, q, state.answers[i])].join(' · ');
}

/// Only a legacy `choice` answers on tap. All other questions advance in
/// order so going back to edit an answer never turns Next into Send.
class _QuestionsCard extends StatefulWidget {
  const _QuestionsCard({
    required this.id,
    required this.questions,
    required this.state,
    required this.responder,
    required this.resolvedLabel,
    this.legacy = false,
    super.key,
  });

  final String id;
  final List<Question> questions;

  /// A plain `choice` request: one tap answers it and Skip dismisses it.
  final bool legacy;
  final RequestState state;
  final RequestResponder responder;
  final String? resolvedLabel;

  @override
  State<_QuestionsCard> createState() => _QuestionsCardState();
}

class _QuestionsCardState extends State<_QuestionsCard> {
  int _current = 0;
  bool _sent = false;
  late final List<Set<int>> _selected = [for (final _ in widget.questions) <int>{}];
  late final List<TextEditingController?> _other = [
    for (final q in widget.questions) q.other ? TextEditingController() : null,
  ];

  @override
  void initState() {
    super.initState();
    for (final (i, c) in _other.indexed) {
      c?.addListener(() {
        if (!mounted) return;
        setState(() {
          // A typed answer replaces a single choice; it adds to several.
          if (c.text.trim().isNotEmpty) {
            if (!widget.questions[i].multiple) _selected[i].clear();
          }
        });
      });
    }
  }

  @override
  void dispose() {
    for (final c in _other) {
      c?.dispose();
    }
    super.dispose();
  }

  bool _answered(int i) => _selected[i].isNotEmpty || (_other[i]?.text.trim().isNotEmpty ?? false);

  QuestionAnswer _answer(int i) {
    final text = _other[i]?.text.trim();
    return QuestionAnswer(
      selected: _selected[i].toList()..sort(),
      other: text == null || text.isEmpty ? null : text,
    );
  }

  void _advance(int step, {bool skip = false}) {
    if (_sent ||
        step != _current ||
        (!skip && !_answered(step)) ||
        (skip && !widget.legacy && (step > 0 || widget.questions.length == 1) && _answered(step))) {
      return;
    }
    if (widget.legacy) {
      setState(() => _sent = true);
      widget.responder.dismiss(widget.id);
      return;
    }
    // Empty answers represent skips on the wire. Clear the draft too so
    // returning to this step shows exactly what will be sent.
    if (skip) {
      _selected[step].clear();
      _other[step]?.clear();
    }
    FocusScope.of(context).unfocus();
    if (step + 1 < widget.questions.length) {
      setState(() => _current++);
      return;
    }
    setState(() => _sent = true);
    widget.responder.answer(widget.id, [for (var i = 0; i < widget.questions.length; i++) _answer(i)]);
  }

  void _select(int step, int option) {
    if (_sent || step != _current) return;
    if (widget.legacy) {
      setState(() => _sent = true);
      widget.responder.choose(widget.id, option);
      return;
    }
    setState(() {
      final chosen = _selected[step];
      if (widget.questions[step].multiple) {
        if (!chosen.remove(option)) chosen.add(option);
      } else {
        final selected = chosen.contains(option);
        chosen.clear();
        if (!selected) chosen.add(option);
        _other[step]?.clear();
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final questions = widget.questions;
    const icon = LucideIcons.messageCircleQuestionMark;
    if (widget.resolvedLabel case final result?) {
      final title = _questionsTitle(l, questions);
      if (widget.state case RequestReplied(:final answers)
          when questions.length > 1 && answers.length == questions.length) {
        return TRDisclosureButton(
          label: Text('$title · ${l.requestAnswered}'),
          content: TRDividedRows(
            children: [
              for (final (i, question) in questions.indexed)
                Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    AppText.support(question.question),
                    AppText.detail(_answerLabel(l, question, answers[i])),
                  ],
                ),
            ],
          ),
        );
      }
      return TRChatRequestCard(icon: icon, title: title, resolvedLabel: result);
    }
    final step = _current;
    final q = questions[step];
    final other = _other[step];
    final last = step == questions.length - 1;
    final skip = (last || step > 0) && !_answered(step);
    final nextLabel = last
        ? l.requestSend
        : skip
        ? l.requestSkip
        : l.requestNext;
    return TRChatRequestCard(
      icon: icon,
      title: q.question,
      description: q.multiple ? l.factMultiple : null,
      header: questions.length > 1 ? AppText.support(l.requestStep(step + 1, questions.length)) : null,
      body: Focus(
        canRequestFocus: false,
        onKeyEvent: (_, event) {
          // A composing IME can consume Enter without sending a Done action.
          if (event is! KeyDownEvent ||
              (event.logicalKey != LogicalKeyboardKey.enter &&
                  event.logicalKey != LogicalKeyboardKey.numpadEnter) ||
              other == null ||
              !other.value.isComposingRangeValid ||
              other.value.composing.isCollapsed) {
            return KeyEventResult.ignored;
          }
          other.clearComposing();
          _advance(step);
          return KeyEventResult.handled;
        },
        child: TRChatRequestOptions(
          key: ValueKey(step),
          options: q.options,
          selected: _selected[step],
          onSelect: (option) => _select(step, option),
          multiple: q.multiple,
          enabled: !_sent,
          otherController: other,
          otherPlaceholder: other == null ? null : l.requestOtherAnswer,
          onOtherSubmitted: other == null ? null : (_) => _advance(step),
        ),
      ),
      secondaryActions: [
        if (step > 0)
          TRButton(
            appearance: AppAction.cancel,
            onPressed: _sent
                ? null
                : () {
                    FocusScope.of(context).unfocus();
                    setState(() => _current = step - 1);
                  },
            child: Text(l.requestPrevious),
          )
        else if (!last || widget.legacy)
          TRButton(
            key: ValueKey('skip-$step'),
            appearance: AppAction.cancel,
            onPressed: _sent ? null : () => _advance(step, skip: true),
            child: Text(l.requestSkip),
          ),
      ],
      actions: [
        if (!widget.legacy)
          TRButton(
            key: ValueKey('advance-$step'),
            intent: AppAction.commit,
            loading: _sent,
            onPressed: _sent || (!last && step == 0 && !_answered(step))
                ? null
                : () => _advance(step, skip: skip),
            child: Text(nextLabel),
          ),
      ],
    );
  }
}
