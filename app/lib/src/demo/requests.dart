import '../core_client.dart';
import 'ledger_request.dart';

/// One pending request per scenario, so every card can be captured alone.
const demoRequests = <String, AgentRequest>{
  'choice': ChoiceRequest(
    question: 'Which subscription emails should the weekly report include?',
    options: ['Shopping and promotions', 'Newsletters and media', 'Social and community alerts'],
  ),
  'questions': QuestionsRequest([
    Question(
      question: 'Which subscription emails should the weekly report include?',
      options: ['Shopping and promotions', 'Newsletters and media', 'Social and community alerts'],
      multiple: true,
      other: true,
    ),
    Question(question: 'How should the report reach you?', options: ['In this chat', 'By email']),
    Question(question: 'Anything to leave out?', other: true),
  ]),
  'ledger': ledgerRequest,
  'command': ApprovalRequest(
    tool: 'env_exec',
    arguments: {'env': 'sandbox-1', 'cmd': 'flutter test --coverage\nscripts/check'},
    summary: '',
    rememberChat: true,
  ),
  'credential': CredentialRequest(
    name: 'GitHub',
    origin: 'https://github.com',
    secretKind: 'login',
    fields: [
      CredentialField(name: 'username', label: 'Username or email', secret: false, optional: false),
      CredentialField(name: 'password', label: 'Password', secret: true, optional: false),
    ],
  ),
  'account': AccountChoiceRequest(
    origin: 'https://github.com',
    accounts: ['work@example.com', 'personal@example.com'],
  ),
  'link': McpLinkRequest(
    server: 'Payments',
    message: 'Approve the payment on the provider page.',
    url: 'https://pay.example.com/approve/123',
  ),
  'form': McpFormRequest(
    server: 'Calendar',
    message: 'Which calendar should the event go to?',
    fields: [
      FormFieldSpec(
        name: 'calendar',
        label: 'Calendar',
        description: null,
        kind: 'choice',
        required: true,
        options: [('work', 'Work'), ('home', 'Home')],
        defaultValue: null,
      ),
      FormFieldSpec(
        name: 'notify',
        label: 'Notify attendees',
        description: null,
        kind: 'boolean',
        required: false,
        options: [],
        defaultValue: true,
      ),
    ],
  ),
};
