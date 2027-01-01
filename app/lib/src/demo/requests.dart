import '../core_client.dart';
import 'ledger_request.dart';

/// One pending request per scenario, so every card can be captured alone.
const demoRequests = <String, AgentRequest>{
  'agent-read': ApprovalRequest(
    tool: 'env_list',
    subject: ApprovalSubject('demo', agentName: 'Planner'),
    rememberChat: true,
    rememberTool: true,
    summary: '',
    arguments: {},
  ),
  'capsule-origin': ApprovalRequest(
    tool: 'fetch',
    subject: ApprovalSubject('weather'),
    rememberChat: true,
    rememberTool: true,
    summary: '',
    arguments: {'capsule': 'weather', 'origin': 'https://weather.example', 'operation': 'GET'},
  ),
  'choice': QuestionsRequest([
    Question(
      question: 'Which subscription emails should the weekly report include?',
      options: ['Shopping and promotions', 'Newsletters and media', 'Social and community alerts'],
      other: true,
    ),
  ]),
  'questions': QuestionsRequest([
    Question(
      question: 'Which subscription emails should the weekly report include?',
      options: ['Shopping and promotions', 'Newsletters and media', 'Social and community alerts'],
      multiple: true,
      other: true,
    ),
    Question(
      question: 'How should the report reach you?',
      options: ['In this chat', 'By email'],
      other: true,
    ),
    Question(question: 'Anything to leave out?', other: true),
  ]),
  'subscriptions': QuestionsRequest([
    Question(
      question: '어떤 구독 메일을 포함할까요?',
      options: ['쇼핑 및 프로모션', '뉴스레터 및 미디어', 'SNS 및 커뮤니티 알림', '앱 및 서비스 업데이트', '거의 읽지 않는 구독'],
      multiple: true,
      other: true,
    ),
    Question(question: '보고서를 어떻게 받아볼까요?', options: ['이 채팅에서 확인', '이메일로 받기'], other: true),
    Question(question: '제외할 발신자가 있나요?', other: true),
  ]),
  'ledger': ledgerRequest,
  'resolve': ApprovalRequest(
    tool: 'browser_resolve',
    summary: '',
    arguments: {
      'profile': 'Studio',
      'tab': 'main',
      'origin': 'https://studio.example',
      'scope': 'once',
      'id': 'modal-12',
      'ref': 17,
      'control': 'Close notice',
    },
  ),
  'dialog': ApprovalRequest(
    tool: 'browser_dialog',
    summary: '',
    arguments: {
      'profile': 'Studio',
      'tab': 'main',
      'action': 'accept',
      'origin': 'https://studio.example',
      'kind': 'confirm',
      'scope': 'once',
      'id': '00387907-d202-4c6f-84ec-04a3569d977e',
    },
  ),
  'schedule': ApprovalRequest(
    tool: 'schedule_create',
    summary: '',
    arguments: {
      'task': {
        'name': '주간 구독 보고서',
        'trigger': {
          'frequency': 'weekly',
          'weekdays': [1],
          'time': '09:00',
          'timezone': 'Asia/Seoul',
          'date': '2030-01-07',
        },
        'action': {'type': 'agent', 'prompt': '지난주 구독 이메일을 정리해 주세요.'},
        'notify': 'always',
      },
      'next_run': '2030-01-07T00:00:00Z',
    },
  ),
  'message': ApprovalRequest(
    tool: 'mcp__mail__send_message',
    action: 'Mail · Send message',
    summary: '',
    arguments: {'to': 'minsu@example.test', 'subject': '주간 업무 보고', 'body': '이번 주 작업 내역을 정리해서 보내드립니다.'},
  ),
  'run-file': ApprovalRequest(
    tool: 'file_preview',
    rememberChat: true,
    summary: '',
    arguments: {
      'id': '6f1c2a34-5b7d-4e8f-9a0b-1c2d3e4f5a6b',
      'javascript': true,
      'actions': [
        {'click': '#theme'},
      ],
    },
  ),
  'instructions': ApprovalRequest(
    tool: 'instructions_write',
    summary: '',
    arguments: {
      'scope': 'agent',
      'agent': 'Reviewer',
      'revision': '3f1c',
      'old': 'List problems by severity.',
      'new': 'List every problem by severity, including minor ones.',
    },
  ),
  'instructions-global': ApprovalRequest(
    tool: 'instructions_write',
    summary: '',
    arguments: {'scope': 'global', 'revision': '3f1c', 'content': 'Keep answers short.'},
  ),
  'command': ApprovalRequest(
    tool: 'env_exec',
    arguments: {
      'env': 'studio-1',
      'cmd': 'flutter test --coverage\nscripts/check',
      'cwd': '/home/alex',
      'timeout_sec': 120,
    },
    summary: '',
  ),
  'credential': CredentialRequest(
    name: 'GitHub',
    origins: ['https://github.com'],
    signIn: false,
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
