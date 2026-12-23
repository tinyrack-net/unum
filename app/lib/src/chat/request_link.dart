part of 'request_card.dart';

class _ExternalLinkCard extends StatefulWidget {
  const _ExternalLinkCard({
    required this.id,
    required this.request,
    required this.state,
    required this.responder,
  });
  final String id;
  final McpLinkRequest request;
  final RequestState state;
  final RequestResponder responder;

  @override
  State<_ExternalLinkCard> createState() => _ExternalLinkCardState();
}

enum _LinkStage { review, launching, failed, confirm, sent }

class _ExternalLinkCardState extends State<_ExternalLinkCard> {
  _LinkStage _stage = _LinkStage.review;
  int _generation = 0;

  @override
  void didUpdateWidget(_ExternalLinkCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.id != widget.id ||
        oldWidget.request.url != widget.request.url ||
        widget.state is! RequestPending) {
      _generation++;
      _stage = _LinkStage.review;
    }
  }

  bool get _busy => _stage == _LinkStage.launching || _stage == _LinkStage.sent;

  Future<void> _open(Uri uri) async {
    if (_busy || widget.state is! RequestPending) return;
    final generation = _generation;
    setState(() => _stage = _LinkStage.launching);
    var launched = false;
    try {
      launched = await launchUrl(uri, mode: LaunchMode.externalApplication, webOnlyWindowName: '_blank');
    } on Exception {
      // Platform errors may contain the full URL. Never surface their text.
    }
    if (!mounted || generation != _generation) return;
    setState(() => _stage = launched ? _LinkStage.confirm : _LinkStage.failed);
  }

  void _reply({required bool done}) {
    if (_busy || widget.state is! RequestPending || (done && _stage != _LinkStage.confirm)) return;
    setState(() => _stage = _LinkStage.sent);
    if (done) {
      widget.responder.linkDone(widget.id);
    } else {
      widget.responder.dismiss(widget.id);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final r = widget.request;
    final uri = _webDestination(r.url);
    final confirm = _stage == _LinkStage.confirm;
    return TRChatRequestCard(
      icon: LucideIcons.externalLink,
      header: uri == null ? null : AppText.support(uri.origin),
      title: l.requestOpenPageTitle(r.server),
      description: r.message,
      resolvedLabel: widget.state is RequestPending ? null : _resolved(l, widget.state),
      body: uri == null
          ? AppText.error(l.requestLinkInvalid)
          : _stage == _LinkStage.failed
          ? AppText.error(l.requestLinkFailed)
          : confirm
          ? TRFlowColumn.related(
              children: [
                AppText.support(l.requestLinkConfirm),
                Align(
                  alignment: AlignmentDirectional.centerStart,
                  child: TRLink(onTap: _busy ? null : () => _open(uri), child: Text(l.requestOpenPage)),
                ),
              ],
            )
          : AppText.support(l.requestLinkReview),
      secondaryActions: [
        TRButton(
          appearance: AppAction.alternative,
          onPressed: _busy ? null : () => _reply(done: false),
          child: Text(l.requestDecline),
        ),
      ],
      actions: [
        if (uri != null && !confirm)
          TRButton(
            appearance: AppAction.submit,
            intent: AppAction.commit,
            leading: const Icon(LucideIcons.externalLink),
            loading: _stage == _LinkStage.launching,
            onPressed: _busy ? null : () => _open(uri),
            child: Text(l.requestOpenPage),
          ),
        if (confirm)
          TRButton(
            intent: AppAction.commit,
            onPressed: () => _reply(done: true),
            child: Text(l.requestIMDone),
          ),
      ],
    );
  }
}
