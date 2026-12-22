import '../core_client.dart';

const _summary = '월별 지출 차트와 카테고리 필터를 추가합니다.';

const ledgerRequest = ApprovalRequest(
  tool: 'capsule_save',
  summary: _summary,
  arguments: {
    'capsule': 'ledger',
    'title': '가계부',
    'revision': 3,
    'follow_up_edits': true,
    'changes': {
      'public/app.js': _after,
      'public/chart.js': _chart,
      'public/styles/app.css': '$_styles\n$_chartStyles',
    },
    'summary': _summary,
    'review': {
      'title': '가계부',
      'comparison': true,
      'before': {'public/app.js': _before, 'public/index.html': _page, 'public/styles/app.css': _styles},
      'after': {
        'public/app.js': _after,
        'public/chart.js': _chart,
        'public/index.html': _page,
        'public/styles/app.css': '$_styles\n$_chartStyles',
      },
    },
  },
);

const _before = '''
const expenses = await fetch('/expenses').then(r => r.json());
const total = document.querySelector('#total');

total.textContent = formatTotal(expenses);

$_formatTotal''';

const _after = '''
import { drawChart } from './chart.js';

const expenses = await fetch('/expenses').then(r => r.json());
const total = document.querySelector('#total');
const filter = document.querySelector('#category');

function render() {
  const category = filter.value;
  const rows = category
    ? expenses.filter(row => row.category === category)
    : expenses;
  total.textContent = formatTotal(rows);
  drawChart(document.querySelector('#chart'), rows);
}

for (const name of new Set(expenses.map(row => row.category))) {
  filter.add(new Option(name, name));
}
filter.hidden = false;
filter.addEventListener('change', render);
render();

$_formatTotal''';

const _formatTotal = '''
function formatTotal(rows) {
  const sum = rows.reduce((n, row) => n + row.amount, 0);
  return sum.toLocaleString('ko-KR') + '원';
}
''';

const _chart = '''
export function drawChart(container, rows) {
  const totals = new Map();
  for (const { date, amount } of rows) {
    const month = date.slice(0, 7);
    totals.set(month, (totals.get(month) ?? 0) + amount);
  }

  const peak = Math.max(1, ...totals.values());
  container.replaceChildren();
  for (const month of [...totals.keys()].sort()) {
    const label = document.createElement('label');
    const bar = document.createElement('meter');
    bar.max = peak;
    bar.value = totals.get(month);
    label.append(month, bar, bar.value.toLocaleString('ko-KR') + '원');
    container.append(label);
  }
}
''';

const _page = '''
<!doctype html>
<html lang="ko">
<meta charset="utf-8">
<title>가계부</title>
<link rel="stylesheet" href="./styles/app.css">
<main>
  <h1>누적 지출</h1>
  <select id="category" aria-label="카테고리" hidden>
    <option value="">전체 카테고리</option>
  </select>
  <output id="total"></output>
  <section id="chart" aria-label="월별 지출"></section>
</main>
<script type="module" src="./app.js"></script>
</html>
''';

const _styles = '''
main { max-width: 42rem; margin: auto; padding: 1rem; }
output { display: block; font: 600 2rem system-ui; }
''';

const _chartStyles = '''
#category { padding: 0.5rem; border-radius: 0.75rem; }
#chart { margin-top: 2rem; font-variant-numeric: tabular-nums; }
#chart label {
  display: grid;
  grid-template-columns: auto 1fr 7rem;
  gap: 1rem;
  text-align: right;
  align-items: center;
}
#chart meter { width: 100%; }
''';
