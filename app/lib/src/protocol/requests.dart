part of '../core_client.dart';

sealed class AgentRequest {
  const AgentRequest();

  static AgentRequest fromJson(Map<String, dynamic> j) => switch (j['kind']) {
    'approval' => ApprovalRequest(
      tool: j['tool'] as String,
      arguments: j['arguments'],
      summary: j['summary'] as String,
      rememberChat: j['remember_chat'] == true,
      rememberService: j['remember_service'] == true,
      rememberTool: j['remember_tool'] == true,
      subject: switch (j['subject']) {
        {'kind': 'agent', 'id': final String id, 'name': final String name} => ApprovalSubject(
          id,
          agentName: name,
        ),
        {'kind': 'capsule', 'id': final String id} => ApprovalSubject(id),
        _ => null,
      },
      action: j['action'] as String?,
    ),
    'choice' => ChoiceRequest(
      question: j['question'] as String,
      options: (j['options'] as List).cast<String>(),
    ),
    'questions' => QuestionsRequest([
      for (final q in (j['questions'] as List).cast<Map<String, dynamic>>())
        Question(
          question: q['question'] as String,
          options: ((q['options'] as List?) ?? const []).cast<String>(),
          multiple: q['multiple'] == true,
          other: q['other'] == true,
        ),
    ]),
    'mcp_form' => McpFormRequest(
      server: j['server'] as String,
      message: j['message'] as String,
      fields: [
        for (final f in j['fields'] as List)
          FormFieldSpec(
            name: (f as Map<String, dynamic>)['name'] as String,
            label: f['label'] as String,
            description: f['description'] as String?,
            kind: f['kind'] as String,
            required: f['required'] as bool? ?? false,
            options: [
              for (final o in (f['options'] as List? ?? const [])) ((o as List)[0] as String, o[1] as String),
            ],
            defaultValue: f['default'],
          ),
      ],
    ),
    'mcp_link' => McpLinkRequest(
      server: j['server'] as String,
      message: j['message'] as String,
      url: j['url'] as String,
    ),
    'mcp_connect' => McpConnectRequest(
      server: j['server'] as String,
      title: j['title'] as String,
      url: j['url'] as String,
      auth: j['auth'] as String,
    ),
    'browser_help' => BrowserHelpRequest(
      j['conversation'] as String,
      browserOrigin(j['origin']),
      (j['public_key'] as List).cast<int>(),
    ),
    'verification' => VerificationRequest(j['origin'] as String, (j['public_key'] as List).cast<int>()),
    'account_choice' => AccountChoiceRequest(
      origin: j['origin'] as String,
      accounts: (j['accounts'] as List).cast<String>(),
    ),
    'credential' => CredentialRequest(
      name: j['name'] as String,
      origins: _origins(j),
      secretKind: j['secret_kind'] as String,
      signIn: j['sign_in'] as bool,
      fields: [
        for (final f in j['fields'] as List)
          CredentialField(
            name: (f as Map<String, dynamic>)['name'] as String,
            label: f['label'] as String,
            secret: f['secret'] as bool? ?? false,
            optional: f['optional'] as bool? ?? false,
          ),
      ],
    ),
    final kind => UnknownRequest(kind as String? ?? '?'),
  };
}

class ApprovalSubject {
  const ApprovalSubject(this.id, {this.agentName});
  final String id;
  final String? agentName;
}

class ApprovalRequest extends AgentRequest {
  const ApprovalRequest({
    required this.tool,
    required this.arguments,
    required this.summary,
    this.rememberChat = false,
    this.rememberService = false,
    this.rememberTool = false,
    this.subject,
    this.action,
  });
  final bool rememberChat, rememberService, rememberTool;
  final ApprovalSubject? subject;
  final String? action;
  final String tool;
  final Object? arguments;
  final String summary;
}

/// A field of an MCP form request (mirrors `proto::client::FormField`).
class FormFieldSpec {
  const FormFieldSpec({
    required this.name,
    required this.label,
    required this.description,
    required this.kind,
    required this.required,
    required this.options,
    required this.defaultValue,
  });
  final String name;
  final String label;
  final String? description;

  /// `string`, `number`, `integer`, `boolean`, `choice` or `multi_choice`.
  final String kind;
  final bool required;

  /// (value, label)
  final List<(String, String)> options;
  final Object? defaultValue;
}

class McpFormRequest extends AgentRequest {
  const McpFormRequest({required this.server, required this.message, required this.fields});
  final String server;
  final String message;
  final List<FormFieldSpec> fields;
}

class McpLinkRequest extends AgentRequest {
  const McpLinkRequest({required this.server, required this.message, required this.url});
  final String server;
  final String message;
  final String url;
}

class McpConnectRequest extends AgentRequest {
  const McpConnectRequest({required this.server, required this.title, required this.url, required this.auth});
  final String server;
  final String title;
  final String url;

  /// `none`, `token` or `oauth`.
  final String auth;
}

class ChoiceRequest extends AgentRequest {
  const ChoiceRequest({required this.question, required this.options});
  final String question;
  final List<String> options;
}

/// One question of a [QuestionsRequest].
class Question {
  const Question({
    required this.question,
    this.options = const [],
    this.multiple = false,
    this.other = false,
  });
  final String question;
  final List<String> options;

  /// Several options may be selected.
  final bool multiple;

  /// The user may type an answer of their own.
  final bool other;
}

/// The answer to one [Question]; nothing selected and no text skips it.
class QuestionAnswer {
  const QuestionAnswer({this.selected = const [], this.other});
  factory QuestionAnswer.fromJson(Map<String, dynamic> j) => QuestionAnswer(
    selected: ((j['selected'] as List?) ?? const []).cast<int>(),
    other: j['other'] as String?,
  );
  final List<int> selected;
  final String? other;
  bool get skipped => selected.isEmpty && (other == null || other!.isEmpty);
  Map<String, Object?> toJson() => {'selected': selected, if (other != null) 'other': other};
}

/// Several questions in one card, answered together.
class QuestionsRequest extends AgentRequest {
  const QuestionsRequest(this.questions);
  final List<Question> questions;
}

class CredentialField {
  const CredentialField({
    required this.name,
    required this.label,
    required this.secret,
    required this.optional,
  });
  final String name;
  final String label;
  final bool secret;
  final bool optional;
}

class BrowserHelpRequest extends AgentRequest {
  const BrowserHelpRequest(this.conversation, this.origin, this.publicKey);
  final String conversation, origin;
  final List<int> publicKey;
}

/// A one-time code for a field the agent picked. The agent says in the chat
/// which code it is.
class VerificationRequest extends AgentRequest {
  const VerificationRequest(this.origin, this.publicKey);
  final String origin;
  final List<int> publicKey;
}

/// Several saved sign-ins fit the page. Answered like a choice.
class AccountChoiceRequest extends AgentRequest {
  const AccountChoiceRequest({required this.origin, required this.accounts});
  final String origin;
  final List<String> accounts;
}

class CredentialRequest extends AgentRequest {
  const CredentialRequest({
    required this.name,
    required this.origins,
    required this.secretKind,
    required this.signIn,
    required this.fields,
  });
  final String name;
  final List<String> origins;

  /// `login` or `api_token`.
  final String secretKind;
  final bool signIn;
  final List<CredentialField> fields;
}

/// A request kind this client does not know yet; shown as text.
class UnknownRequest extends AgentRequest {
  const UnknownRequest(this.kind);
  final String kind;
}

sealed class RequestState {
  const RequestState();

  static RequestState fromJson(Map<String, dynamic> j) => switch (j['state']) {
    'pending' => const RequestPending(),
    'approved' => const RequestApproved(),
    'denied' => const RequestDenied(),
    'chosen' => RequestChosen(j['option'] as int),
    'replied' => RequestReplied([
      for (final a in (j['answers'] as List).cast<Map<String, dynamic>>()) QuestionAnswer.fromJson(a),
    ]),
    'stored' => RequestStored(j['secret'] as String),
    'connected' => const RequestConnected(),
    'connection_failed' => const RequestConnectionFailed(),
    'answered' => const RequestAnswered(),
    'dismissed' => const RequestDismissed(),
    _ => const RequestCancelled(),
  };
}

class RequestPending extends RequestState {
  const RequestPending();
}

class RequestApproved extends RequestState {
  const RequestApproved();
}

class RequestDenied extends RequestState {
  const RequestDenied();
}

class RequestChosen extends RequestState {
  const RequestChosen(this.option);
  final int option;
}

class RequestReplied extends RequestState {
  const RequestReplied(this.answers);
  final List<QuestionAnswer> answers;
}

class RequestStored extends RequestState {
  const RequestStored(this.secret);
  final String secret;
}

class RequestConnected extends RequestState {
  const RequestConnected();
}

class RequestConnectionFailed extends RequestState {
  const RequestConnectionFailed();
}

class RequestAnswered extends RequestState {
  const RequestAnswered();
}

class RequestDismissed extends RequestState {
  const RequestDismissed();
}

class RequestCancelled extends RequestState {
  const RequestCancelled();
}
