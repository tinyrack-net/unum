(() => {
  const $ = selector => document.querySelector(selector);
  const el = (name, text, cls) => {
    const node = document.createElement(name);
    if (text != null) node.textContent = text;
    if (cls) node.className = cls;
    return node;
  };
  const sources = [
    ['flutter', 'Flutter', 'https://github.com/flutter/flutter/releases.atom'],
    ['k8s', 'Kubernetes', 'https://kubernetes.io/feed.xml'],
    ['github', 'GitHub', 'https://blog.github.com/feed/'],
    ['geek', 'GeekNews', 'https://feeds.feedburner.com/geeknews-feed'],
  ].map(([id, name, url]) => {
    const label = el('label');
    const check = el('input');
    check.type = 'checkbox';
    check.checked = true;
    const caption = el('span', name);
    caption.append(el('small', new URL(url).hostname));
    label.title = url;
    label.append(check, caption);
    $('#choices').append(label);
    return {id, name, url, check};
  });
  const sourceName = id => sources.find(s => s.id === id)?.name ?? id;
  const selected = () => sources.filter(s => s.check.checked);
  let busy = false, items = null;
  function controls() {
    $('#selected').textContent = `${selected().length} / ${sources.length}`;
    for (const {check} of sources) check.disabled = busy;
    $('#collect').disabled = busy || !selected().length;
    $('#collect span').textContent = busy ? '수집 중' : '수집하기';
  }
  $('#choices').onchange = controls;
  $('#sources').open = !matchMedia('(max-width: 700px)').matches;
  function article(item) {
    const row = el('article');
    row.append(el('strong', sourceName(item.source), 'top source ' + item.source),
      el('h2', item.title), el('p', item.summary));
    const actions = el('div', null, 'actions');
    // The guest cannot open popups or write to the clipboard. Allow manual copy.
    if (/^https?:\/\//i.test(item.link)) {
      const link = el('details');
      link.append(el('summary', '원문 주소'), el('div', item.link, 'url'));
      actions.append(link);
    }
    row.append(actions);
    return row;
  }
  function render() {
    const q = $('#query').value.trim().toLowerCase();
    const rows = (items ?? []).filter(({title, summary}) =>
      title.toLowerCase().includes(q) || summary.toLowerCase().includes(q)).map(article);
    $('#count').textContent = busy ? '수집 중' : `${rows.length}건`;
    if (!rows.length) rows.push(el('p', busy ? '기사를 수집하고 있습니다.' :
      !items ? '소스를 선택하고 수집을 시작하세요.' :
      items.length ? '조건에 맞는 글이 없습니다.' : '수집한 글이 없습니다.', 'empty'));
    $('#list').replaceChildren(...rows);
  }
  $('#query').oninput = render;
  $('#collect').onclick = async () => {
    if (busy || !selected().length) return;
    busy = true;
    items = null;
    controls();
    render();
    $('#error').textContent = '';
    const report = $('#report');
    report.textContent = '';
    try {
      const sources = selected().map(({id,url}) => ({id,url}));
      const res = await fetch('/api/collect', {
        method:'POST', headers:{'Content-Type':'application/json'}, body:JSON.stringify({sources}),
      });
      if (!res.ok) throw Error();
      const data = await res.json();
      items = data.items;
      report.append(el('strong', `수집 ${items.length}건 · 실패 ${data.failed}곳`));
      for (const r of data.results) {
        const detail = r.ok ? `${r.count}건${r.truncated ? ' (일부 표시)' : ''}` : `실패${r.status ? ' · HTTP ' + r.status : ''}`;
        report.append(el('div', `${sourceName(r.id)} · ${detail}`, r.ok ? '' : 'failure'));
      }
    } catch {
      $('#error').textContent = '수집에 실패했습니다. 다시 시도하세요.';
    } finally {
      busy = false;
      controls();
      render();
    }
  };
  controls();
  render();
})();
