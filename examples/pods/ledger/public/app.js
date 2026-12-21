(() => {
  'use strict';
  const $ = id => document.getElementById(id);
  const won = n => n.toLocaleString('ko-KR') + '원';
  const sum = rows => rows.reduce((s, row) => s + row.amount, 0);
  const categories = [
    ['카페', /커피|카페|라떼|스벅|스타벅스|아메리카노|디저트/, '#f6ad44',
      'M4 6h13v7a6 6 0 0 1-6 6h-1a6 6 0 0 1-6-6zM17 7h2a3 3 0 0 1 0 6h-2M3 22h16'],
    ['식비', /아침|점심|저녁|식사|식당|밥|고기|치킨|피자|배달|간식|빵|외식|야식/, '#8465ff',
      'M4 3v6q3 5 6 0V3M7 3v18M19 21V3q-5 3-5 11h5'],
    ['교통', /지하철|버스|택시|주유|기차|교통|주차|KTX/i, '#20bbad',
      'M5 6q0-3 3-3h8q3 0 3 3v12H5zM5 11h14M8 18l-3 4m11-4 3 4M9 15h.1M15 15h.1'],
    ['생활', /마트|장보기|쇼핑|편의점|생필품|쿠팡|다이소|세제|옷/, '#5798fa',
      'M4 8h16l1 13H3zM8 10V6a4 4 0 0 1 8 0v4'],
    ['문화', /영화|서점|전시|도서|책|공연|뮤지컬|콘서트|게임/, '#fa7998',
      'M3 5h18v5a2 2 0 0 0 0 4v5H3v-5a2 2 0 0 0 0-4zM15 6v2m0 3v2m0 3v2'],
    ['기타', /.*/, '#91a0ba', 'M5 12h1m6 0h1m6 0h1']
  ];
  const node = (tag, text = '') => {
    const el = document.createElement(tag);
    el.textContent = text;
    return el;
  };
  function svg(tag, attrs) {
    const el = document.createElementNS('http://www.w3.org/2000/svg', tag);
    for (const key in attrs) el.setAttribute(key, attrs[key]);
    return el;
  }
  let rows, filter = '전체';
  function history() {
    const visible = rows.filter(r => filter === '전체' || r.cat[0] === filter);
    const order = [0, -1, 1][$('sort').selectedIndex];
    if (order) visible.sort((a, b) => order * (a.amount - b.amount));
    $('count').textContent = visible.length + '건';
    $('list').replaceChildren(...visible.map(({item, amount, cat}) => {
      const li = node('li');
      const icon = svg('svg', {viewBox:'0 0 24 24', 'aria-hidden':true});
      icon.append(svg('path', {d:cat[3], stroke:cat[2], fill:'none', 'stroke-width':2,
        'stroke-linecap':'round', 'stroke-linejoin':'round'}));
      li.append(icon, node('b', item), node('small', cat[0]), node('strong', won(amount)));
      return li;
    }));
    if (!rows.length) $('list').append(node('li', '첫 지출을 추가해 보세요.'));
  }
  function render({total, items}) {
    rows = items.map(r => ({...r, cat: categories.find(c => c[1].test(r.item))}));
    const groups = categories.map(cat => {
      const entries = rows.filter(r => r.cat === cat);
      return {cat, amount:sum(entries), count:entries.length};
    }).filter(g => g.count).sort((a,b) => b.amount - a.amount);
    const n = rows.length, subtotal = sum(rows);
    const scope = n ? `최근 ${n}건` : '내역 없음';
    document.querySelectorAll('.scope').forEach(el => el.textContent = scope);
    $('total').textContent = won(total);
    $('recent').textContent = n ? `${scope} 합계　${won(subtotal)}` : '아직 지출이 없어요';
    $('center').replaceChildren(node('small', '카테고리'), node('strong', groups.length + '개'));
    $('legend').replaceChildren();
    $('breakdown').replaceChildren();
    $('donut').replaceChildren();
    let start = 0;
    for (const {cat:[name,,color], amount, count} of groups) {
      const share = 100 * amount / subtotal;
      const pct = share < 1 ? '<1%' : Math.round(share) + '%';
      const gap = groups.length > 1 ? Math.min(1, share / 4) : 0;
      $('donut').append(svg('circle', {cx:50, cy:50, r:42, pathLength:100, stroke:color,
        'stroke-dasharray':`${share-gap} 100`, 'stroke-dashoffset':-start}));
      start += share;
      const dot = svg('svg', {width:9, height:9, 'aria-hidden':true});
      dot.append(svg('circle', {cx:4.5, cy:4.5, r:4.5, fill:color}));
      const label = node('li');
      label.append(dot, name, node('b', pct));
      $('legend').append(label);
      const detail = node('li');
      const bar = svg('svg', {width:'100%', height:6, 'aria-hidden':true});
      bar.append(svg('rect', {width:share+'%', height:6, fill:color, rx:3}));
      detail.append(node('b', name), node('small', `${count}건 · ${pct}`), node('strong', won(amount)), bar);
      $('breakdown').append(detail);
    }
    $('metrics').replaceChildren();
    if (n) {
      const max = rows.reduce((a,b) => a.amount >= b.amount ? a : b);
      const top = groups[0];
      for (const [title, value] of [
        ['건당 평균', won(Math.round(subtotal/n))], ['최대 지출 · '+max.item, won(max.amount)],
        ['최다 지출 분야 · '+top.cat[0], won(top.amount)]
      ]) {
        const metric = node('div');
        metric.append(node('small', title), node('strong', value));
        $('metrics').append(metric);
      }
    } else $('metrics').append('분석할 지출이 없어요.');
    filter = '전체';
    $('filters').replaceChildren(...[filter, ...groups.map(g => g.cat[0])].map(name => {
      const btn = node('button', name);
      btn.setAttribute('aria-pressed', name === filter);
      btn.onclick = () => {
        filter = name;
        for (const el of $('filters').children) el.setAttribute('aria-pressed', el === btn);
        history();
      };
      return btn;
    }));
    history();
    $('dashboard').hidden = false;
    $('status').hidden = true;
    $('add').disabled = false;
  }
  function view(summary) {
    $('history').setAttribute('aria-pressed', !summary);
    $('summary').setAttribute('aria-pressed', summary);
    $('records').hidden = summary;
    $('insights').hidden = !summary;
  }
  $('summary').onclick = () => view(true);
  $('history').onclick = () => view(false);
  $('sort').onchange = history;
  const dialog = document.querySelector('dialog');
  $('add').onclick = () => dialog.showModal();
  $('cancel').onclick = () => dialog.close();
  dialog.oncancel = e => { if ($('save').disabled) e.preventDefault(); };
  document.querySelector('form').onsubmit = async e => {
    e.preventDefault();
    const item = $('item').value.trim(), amount = Number($('amount').value);
    if (!item) {
      $('error').textContent = '항목을 입력하세요.';
      return;
    }
    if ($('save').disabled) return;
    const form = e.currentTarget;
    for (const el of form.elements) el.disabled = true;
    $('error').textContent = '저장 중…';
    try {
      const res = await fetch('/api/expenses', {
        method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({item, amount})
      });
      if (!res.ok) throw Error();
      $('sort').selectedIndex = 0;
      render(await res.json());
      view(false);
      form.reset();
      dialog.close();
      $('error').textContent = '';
    } catch {
      $('error').textContent = '저장 여부를 확인할 수 없어요. 내역을 다시 불러오세요.';
      $('retry').hidden = false;
    } finally {
      for (const el of form.elements) el.disabled = false;
    }
  };
  async function load() {
    $('retry').hidden = $('dashboard').hidden = $('add').disabled = true;
    $('status').hidden = false;
    $('status').textContent = '내역을 불러오는 중…';
    try {
      const res = await fetch('/api/expenses');
      if (!res.ok) throw Error();
      render(await res.json());
    } catch {
      $('status').textContent = '내역을 불러오지 못했어요.';
      $('retry').hidden = false;
    }
  }
  $('retry').onclick = load;
  load();
})();
