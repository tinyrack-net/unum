import '../product_layout.dart' show AppGap;
import '../action_roles.dart';

import 'package:unum_app/src/l10n/localization.dart';

import 'dart:convert';
import 'dart:typed_data';

import 'package:pinenacl/x25519.dart' as nacl;

import 'package:flutter/services.dart' show KeyDownEvent, LogicalKeyboardKey;
import 'package:lucide_flutter/lucide_flutter.dart';
import 'package:material_ui/material_ui.dart';
import 'package:tinyrack_ui/tinyrack_ui.dart';

import '../core_client.dart';
import 'activity.dart' show describeAction;
import '../mcp_connect.dart';
import '../text_roles.dart';

import 'package:url_launcher/url_launcher.dart';

import 'action_facts.dart';
import 'browser_viewer.dart';
import 'capsule_source_review.dart';

part 'capsule_approval.dart';
part 'request_questions.dart';
part 'request_forms.dart';
part 'request_link.dart';
part 'request_approval.dart';

/// Answers to a request, sent on the chat socket.
abstract interface class RequestResponder {
  /// For actions that call the REST API first (connecting an MCP server).
  CoreApi get api;
  void approve(String request, {ApprovalScope scope = ApprovalScope.once});
  void connected(String request);
  void connectionFailed(String request);
  void submitForm(String request, Map<String, Object?> values);
  void linkDone(String request);
  void deny(String request);
  void choose(String request, int option);
  void answer(String request, List<QuestionAnswer> answers);
  void dismiss(String request);
  void verify(String request, List<int> sealedCode);
  void submitCredential(String request, Map<String, String> fields);
}

/// A request from the agent in the transcript: pending, it asks; resolved,
/// it collapses to one line. Cards hold only the form: the agent explains in
/// the chat what it needs and why.
class RequestCard extends StatefulWidget {
  const RequestCard({
    required this.id,
    required this.request,
    required this.state,
    required this.responder,
    super.key,
  });

  final String id;
  final AgentRequest request;
  final RequestState state;
  final RequestResponder responder;

  @override
  State<RequestCard> createState() => _RequestCardState();
}

class _RequestCardState extends State<RequestCard> with AutomaticKeepAliveClientMixin {
  // A restored request can mount before its sliver row has parent data.
  // Wait until layout before asking the list to retain unfinished input.
  bool _ready = false;

  @override
  bool get wantKeepAlive => _ready && widget.state is RequestPending;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _ready = true;
      if (wantKeepAlive) updateKeepAlive();
    });
  }

  @override
  void didUpdateWidget(RequestCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_ready && (oldWidget.state is RequestPending) != wantKeepAlive) updateKeepAlive();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    final RequestCard(:id, :request, :state, :responder) = widget;
    final pending = state is RequestPending;
    return switch (request) {
      final ApprovalRequest r => _ApprovalCard(id: id, request: r, state: state, responder: responder),
      final ChoiceRequest r => _QuestionsCard(
        key: ValueKey(id),
        id: id,
        questions: [Question(question: r.question, options: r.options)],
        legacy: true,
        state: state,
        responder: responder,
        resolvedLabel: switch (state) {
          RequestPending() => null,
          RequestChosen(:final option) when option >= 0 && option < r.options.length => r.options[option],
          _ => _resolved(context.l10n, state),
        },
      ),
      final QuestionsRequest r => _QuestionsCard(
        key: ValueKey(id),
        id: id,
        questions: r.questions,
        state: state,
        responder: responder,
        resolvedLabel: pending ? null : _repliedLabel(context.l10n, r.questions, state),
      ),
      final AccountChoiceRequest r => TRChatRequestCard(
        icon: LucideIcons.userRound,
        eyebrow: _host(r.origin),
        title: context.l10n.requestAccountTitle,
        resolvedLabel: pending
            ? null
            : switch (state) {
                RequestChosen(:final option) when option >= 0 && option < r.accounts.length =>
                  r.accounts[option],
                _ => _resolved(context.l10n, state),
              },
        body: TRChatRequestOptions(
          options: r.accounts,
          selected: const {},
          onSelect: (i) => responder.choose(id, i),
        ),
        secondaryActions: [
          TRButton(
            appearance: AppAction.cancel,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.requestNotNow),
          ),
        ],
      ),
      final BrowserHelpRequest r => TRChatRequestCard(
        icon: LucideIcons.globe,
        eyebrow: context.l10n.browserTake,
        title: r.origin.isEmpty ? context.l10n.browserEmpty : context.l10n.requestHelp(_host(r.origin)),
        description: context.l10n.requestHelpPrivate,
        resolvedLabel: pending
            ? null
            : state is RequestAnswered
            ? context.l10n.requestControlReturned
            : context.l10n.chatCancelled,
        secondaryActions: [
          TRButton(
            appearance: AppAction.cancel,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.commonCancel),
          ),
        ],
        actions: [
          TRButton(
            intent: AppAction.commit,
            onPressed: () => showTRViewer<void>(
              context: context,
              builder: (_) => BrowserViewer(request: r, id: id, api: responder.api),
            ),
            child: Text(context.l10n.requestOpenBrowser),
          ),
        ],
      ),
      final VerificationRequest r => _VerificationCard(
        key: ValueKey(id),
        id: id,
        request: r,
        state: state,
        responder: responder,
      ),
      final CredentialRequest r => _CredentialCard(
        key: ValueKey(id),
        id: id,
        request: r,
        state: state,
        responder: responder,
      ),
      final McpConnectRequest r => _McpConnectCard(id: id, request: r, state: state, responder: responder),
      final McpFormRequest r => _McpFormCard(id: id, request: r, state: state, responder: responder),
      final McpLinkRequest r => _ExternalLinkCard(id: id, request: r, state: state, responder: responder),
      UnknownRequest(:final kind) => TRChatRequestCard(
        icon: LucideIcons.circleHelp,
        title: context.l10n.requestUnsupported(kind.toString()),
        resolvedLabel: pending ? null : _resolved(context.l10n, state),
        secondaryActions: [
          TRButton(
            appearance: AppAction.cancel,
            onPressed: () => responder.dismiss(id),
            child: Text(context.l10n.requestDismiss),
          ),
        ],
      ),
    };
  }
}

/// The host of an origin, for the one line naming where a form goes.
String _host(String origin) {
  final uri = Uri.tryParse(origin);
  if (uri == null || uri.host.isEmpty || uri.scheme != 'https') return origin;
  return uri.authority;
}

String _resolved(AppLocalizations l, RequestState state, {bool approvals = false}) => switch (state) {
  RequestApproved() => l.requestAllowed,
  RequestDenied() => l.requestDenied,
  RequestChosen() || RequestReplied() => l.requestAnswered,
  RequestStored() => l.requestSavedToTheVault,
  RequestConnected() => l.requestConnected,
  RequestConnectionFailed() => l.authConnectionFailed,
  RequestAnswered() => l.requestAnswered,
  RequestDismissed() => approvals ? l.requestDenied : l.requestSkipped,
  RequestCancelled() => l.chatCancelled,
  RequestPending() => '',
};

/// No active controls, even for an interrupted request in an old snapshot.
class ResolvedRequest extends StatelessWidget {
  const ResolvedRequest({required this.request, required this.state, super.key});
  final AgentRequest request;
  final RequestState state;

  @override
  Widget build(BuildContext context) {
    final l = context.l10n;
    final result = switch ((request, state)) {
      (ChoiceRequest(:final options), RequestChosen(:final option))
          when option >= 0 && option < options.length =>
        options[option],
      (AccountChoiceRequest(:final accounts), RequestChosen(:final option))
          when option >= 0 && option < accounts.length =>
        accounts[option],
      (QuestionsRequest(:final questions), RequestReplied()) => _repliedLabel(l, questions, state),
      (_, RequestPending()) => l.chatCancelled,
      _ => _resolved(l, state, approvals: request is ApprovalRequest),
    };
    return TRChatRequestCard(
      icon: LucideIcons.messageSquare,
      title: switch (request) {
        ApprovalRequest(tool: 'capsule_capture') => l.activityCaptureCapsule,
        ApprovalRequest(tool: 'capsule_save') => l.activitySaveCapsule,
        final ApprovalRequest approval when _capsuleActions.contains(approval.tool) => describeAction(
          approval.tool,
          approval.arguments,
          messages: l,
        ).label,
        final ApprovalRequest approval => _approvalDecision(l, approval).resolved,
        ChoiceRequest(:final question) => question,
        QuestionsRequest(:final questions) => _questionsTitle(l, questions),
        AccountChoiceRequest() => l.requestAccountTitle,
        BrowserHelpRequest(:final origin) => l.requestHelp(_host(origin)),
        CredentialRequest(:final name) => name,
        VerificationRequest(:final origin) => _host(origin),
        McpConnectRequest(:final title) => title,
        McpFormRequest(:final message) => message,
        McpLinkRequest(:final server) => l.requestOpenPageTitle(server),
        UnknownRequest(:final kind) => l.requestUnsupported(kind),
      },
      resolvedLabel: result,
    );
  }
}
