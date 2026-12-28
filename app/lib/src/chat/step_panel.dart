part of 'chat_page.dart';

bool _isStep(_Item? item) =>
    item is _ToolItem || item is _RunItem || item is _SummaryItem && item.checkpoint == null;

String? _stepId(_Item item) => switch (item) {
  _ToolItem(:final id) => id,
  _RunItem(:final run) => run.id,
  _SummaryItem(:final id, checkpoint: null) => 'thought-$id',
  _ => null,
};

TRChatToolStatus _stepStatus(_Item item) => switch (item) {
  _ToolItem(:final status) => status,
  _RunItem(:final run) =>
    run.active
        ? TRChatToolStatus.running
        : switch (run.status) {
            'completed' => TRChatToolStatus.succeeded,
            'failed' => TRChatToolStatus.failed,
            _ => TRChatToolStatus.denied,
          },
  _ => TRChatToolStatus.succeeded,
};

String _stepLabel(AppLocalizations l, _Item item) => switch (item) {
  _ToolItem(:final name, :final arguments) => describeAction(name, arguments, messages: l).label,
  _RunItem(:final run) => run.title,
  _ => l.chatThoughtProcess,
};

String _stepStatusLabel(AppLocalizations l, _Item item) => switch (item) {
  _RunItem(:final run) => l.statusLabel(run.status),
  _ToolItem(cancelled: true) => l.chatCancelled,
  _ => switch (_stepStatus(item)) {
    TRChatToolStatus.running => l.chatRunning,
    TRChatToolStatus.failed => l.chatFailed,
    TRChatToolStatus.denied => l.chatNotAllowed,
    TRChatToolStatus.succeeded => l.chatDone,
  },
};

/// The step an open panel shows. Kept by id: a snapshot replaces the items.
class _StepPanel extends ChangeNotifier {
  _StepPanel(this._read, this.id) : steps = _read(id);
  final List<_Item> Function(String) _read;
  String id;
  List<_Item> steps;

  int get index => steps.indexWhere((step) => _stepId(step) == id);
  _Item get item => steps[index];

  void refresh() {
    final next = _read(id);
    // A step that left the loaded window, or became a form, keeps its content.
    if (next.any((step) => _stepId(step) == id)) steps = next;
    notifyListeners();
  }

  void move(int by) {
    id = _stepId(steps[index + by])!;
    refresh();
  }
}

class _StepPanelTitle extends StatelessWidget {
  const _StepPanelTitle(this.panel);
  final _StepPanel panel;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: panel,
    builder: (context, _) => Text(_stepLabel(context.l10n, panel.item)),
  );
}

class _StepPanelBody extends StatefulWidget {
  const _StepPanelBody(this.panel);
  final _StepPanel panel;
  @override
  State<_StepPanelBody> createState() => _StepPanelBodyState();
}

class _StepPanelBodyState extends State<_StepPanelBody> {
  late String _id = widget.panel.id;

  @override
  void initState() {
    super.initState();
    widget.panel.addListener(_changed);
  }

  @override
  void dispose() {
    widget.panel.removeListener(_changed);
    super.dispose();
  }

  void _changed() {
    // Another step starts at its top. New output never moves the reader.
    if (_id != widget.panel.id) Scrollable.maybeOf(context)?.position.jumpTo(0);
    setState(() => _id = widget.panel.id);
  }

  @override
  Widget build(BuildContext context) =>
      SelectionArea(key: ValueKey(_id), child: _stepDetails(widget.panel.item));
}

Widget _inlineStep(BuildContext context, _Item item) => ConstrainedBox(
  key: ValueKey(_stepId(item)),
  constraints: const BoxConstraints(maxHeight: TRMeasurements.measureXl),
  child: SingleChildScrollView(primary: false, child: SelectionArea(child: _stepDetails(item))),
);

Widget _stepDetails(_Item item) => switch (item) {
  _ToolItem() => ActionDetails(tool: item.name, arguments: item.arguments, output: item.output),
  _SummaryItem(:final live) => ValueListenableBuilder<String>(
    valueListenable: live,
    // Model reasoning must not load remote images.
    builder: (_, text, _) => ChatMarkdown(text, localOnly: true, transcript: true),
  ),
  _ => const SizedBox.shrink(),
};

class _StepPanelActions extends StatelessWidget {
  const _StepPanelActions(this.panel);
  final _StepPanel panel;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: panel,
    builder: (context, _) {
      final l = context.l10n;
      final index = panel.index, count = panel.steps.length;
      return Row(
        mainAxisSize: MainAxisSize.min,
        spacing: TRLayoutGap.action,
        children: [
          TRIconButton(
            appearance: AppAction.auxiliary,
            label: l.chatPreviousStep,
            icon: const Icon(LucideIcons.chevronLeft),
            onPressed: index > 0 ? () => panel.move(-1) : null,
          ),
          AppText.support('${index + 1} / $count'),
          TRIconButton(
            appearance: AppAction.auxiliary,
            label: l.chatNextStep,
            icon: const Icon(LucideIcons.chevronRight),
            onPressed: index + 1 < count ? () => panel.move(1) : null,
          ),
          // A sheet has its own close button in the title.
          if (context.findAncestorWidgetOfExactType<TRDialog>() != null)
            TRButton(
              appearance: AppAction.alternative,
              onPressed: () => Navigator.pop(context),
              child: Text(MaterialLocalizations.of(context).closeButtonLabel),
            ),
        ],
      );
    },
  );
}
