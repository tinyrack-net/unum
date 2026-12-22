(() => {
  'use strict';
  const $ = id => document.getElementById(id);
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
