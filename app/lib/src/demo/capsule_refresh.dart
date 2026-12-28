/// Synthetic capsule that refreshes itself, one scenario per visible state.
const demoRefreshScenes = {
  'capsules.refresh.consent',
  'capsules.refresh.running',
  'capsules.refresh.updated',
  'capsules.refresh.login',
  'capsules.refresh.attention',
  'capsules.refresh.failed',
};

class DemoCapsuleRefresh {
  DemoCapsuleRefresh(this.scenario);
  final String scenario;
  final _saved = DateTime.now().subtract(const Duration(hours: 5)).millisecondsSinceEpoch;
  int generation = 7;
  int? _started, _finished;
  String _state = 'idle';
  int _reads = 0;

  late final summary = <String, dynamic>{
    'id': 'sales',
    'title': 'Store sales',
    'revision': 1,
    'icon': 'chart',
    'color': 'teal',
    'description': 'Daily sales from the store dashboard.',
    'has_view': true,
    'has_browser': true,
    'tools': ['refresh'],
    'browser': scenario != 'capsules.refresh.consent',
    'internet': false,
    'personal_data': false,
    'refresh': scenario != 'capsules.refresh.consent' && scenario != 'capsules.refresh.details',
    'refresh_request': {
      'tool': 'refresh',
      'calls': ['browser_open', 'browser_snapshot'],
      'fetch': <String>[],
      'profile': '00000000-0000-4000-8000-000000000001',
      'profile_name': 'Work',
      'origins': ['https://store.example.com', 'https://reports.example.com'],
      'blockers': [
        {
          'type': 'modal',
          'message': 'Report not ready',
          'button': 'Close',
          'action': 'dismiss',
          'onResolved': 'report_error',
        },
        {'type': 'loading', 'action': 'wait', 'timeoutMs': 5000},
      ],
      'min_interval_seconds': 300,
    },
  };

  int get _now => DateTime.now().millisecondsSinceEpoch;

  Map<String, dynamic> start() {
    if (_state != 'running') {
      _started = _now;
      _finished = null;
      _reads = 0;
      _state = 'running';
    }
    return status();
  }

  Map<String, dynamic> read() {
    if (_state == 'running' && scenario != 'capsules.refresh.running' && ++_reads == 1) {
      _finished = _now;
      _state = switch (scenario) {
        'capsules.refresh.login' => 'login_required',
        'capsules.refresh.attention' => 'needs_attention',
        'capsules.refresh.failed' => 'failed',
        _ => 'succeeded',
      };
      if (_state == 'succeeded') generation++;
    }
    return status();
  }

  Map<String, dynamic> status() => {
    'state': _state,
    'run': _started == null ? null : 'run-$_started',
    'started_at': _started,
    'finished_at': _finished,
    'last_success_at': _state == 'succeeded' ? _finished : _saved,
    'generation': generation,
    'message': switch (_state) {
      'failed' => 'The refresh took too long and was stopped.',
      'needs_attention' =>
        'Your permissions ask before a step of this refresh. Run it from a chat to answer.',
      _ => null,
    },
    'login_url': _state == 'login_required' ? 'https://store.example.com/login' : null,
  };

  Map<String, dynamic> bundle() => {
    'revision': summary['revision'],
    'generation': generation,
    'html': '<main><p id="day"></p><h1 id="total">…</h1><ul id="rows"></ul></main>',
    'css':
        ':root{color-scheme:light dark}body{margin:0;font:16px system-ui;background:light-dark(#f5f7f7,#121716);color:light-dark(#182422,#e5eeec)}'
        'main{max-width:560px;margin:0 auto;padding:32px 20px}p{margin:0;opacity:.7}h1{margin:4px 0 24px;font-size:40px}'
        'ul{list-style:none;margin:0;padding:0}li{display:flex;justify-content:space-between;padding:14px 0;border-top:1px solid light-dark(#d5dfdd,#2b3634)}',
    'js': r'''
const load = async () => {
  const response = await fetch('/api/sales');
  if (!response.ok) return;
  const data = await response.json();
  document.querySelector('#day').textContent = data.day;
  document.querySelector('#total').textContent = data.total;
  document.querySelector('#rows').replaceChildren(...data.rows.map(([name, value]) => {
    const row = document.createElement('li');
    row.append(Object.assign(document.createElement('span'), {textContent:name}),
      Object.assign(document.createElement('strong'), {textContent:value}));
    return row;
  }));
};
addEventListener('unum:refresh', ({detail}) => { if (detail.state === 'succeeded') load(); });
load();
''',
  };

  Map<String, dynamic> page() {
    final fresh = generation > 7;
    return {
      'day': fresh ? 'Today' : 'Yesterday',
      'total': fresh ? r'$2,840' : r'$1,920',
      'rows': [
        ['Coffee beans', fresh ? r'$1,480' : r'$960'],
        ['Mugs', fresh ? r'$820' : r'$610'],
        ['Filters', fresh ? r'$540' : r'$350'],
      ],
    };
  }
}
