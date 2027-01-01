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
  let busy = false, stale = true, saved = false, editing;
  let filters = new URLSearchParams();
  function controls() {
    $('#selected').textContent = `${selected().length} / ${sources.length}`;
    for (const node of document.querySelectorAll('button, input')) {
      node.disabled = busy || (stale && !!node.closest('#list, #edit')) ||
        (node.matches('#edit .primary') && !!$('#editError').textContent);
    }
    $('#cancel').disabled = busy;
    $('#collect').disabled = busy || !selected().length;
    $('#all').setAttribute('aria-pressed', !saved);
    $('#saved').setAttribute('aria-pressed', saved);
  }
  $('#choices').onchange = controls;
  $('#sources').open = !matchMedia('(max-width: 700px)').matches;
  async function api(path, payload) {
    const res = await fetch('/api/' + path, payload ? {
      method: 'POST', headers: {'Content-Type':'application/json'}, body: JSON.stringify(payload),
    } : {});
    const data = await res.json();
    if (!res.ok || data.ok !== true) throw new Error('request');
    return data;
  }
  function article(item) {
    const row = el('article');
    const top = el('div', null, 'top');
    const bookmark = el('button', item.saved ? '저장됨' : '저장', 'bookmark');
    bookmark.setAttribute('aria-pressed', item.saved);
    bookmark.onclick = () => update(item, !item.saved, item.tags);
    top.append(el('strong', sourceName(item.source), 'source ' + item.source), bookmark);
    row.append(top, el('h2', item.title), el('p', item.summary));
    const actions = el('div', null, 'actions');
    for (const tag of item.tags) {
      const button = el('button', '#' + tag, 'chip');
      button.onclick = () => { $('#tag').value = tag; search(saved); };
      actions.append(button);
    }
    const edit = el('button', item.tags.length ? '태그 편집' : '+ 태그 추가');
    edit.onclick = () => {
      editing = item;
      $('#headline').textContent = item.title;
      $('#tags').value = item.tags.join(', ');
      $('#editError').textContent = '';
      controls(); $('dialog').showModal();
    };
    actions.append(edit);
    // The guest cannot open popups or write to the clipboard. Allow manual copy.
    if (/^https?:\/\//i.test(item.link)) {
      const link = el('details');
      link.append(el('summary', '원문 주소'), el('div', item.link, 'url'));
      actions.append(link);
    }
    row.append(actions);
    return row;
  }
  async function read() {
    const data = await api('search?' + filters);
    const rows = data.items.map(article);
    if (!rows.length) rows.push(el('p', saved || filters.get('q') || filters.get('tag') ?
      '조건에 맞는 글이 없습니다.' : '소스를 선택하고 첫 수집을 시작하세요.', 'empty'));
    $('#list').replaceChildren(...rows);
    $('#round').textContent = `${data.round}회차`;
    $('#count').textContent = `${data.items.length}건`;
    stale = false;
  }
  async function run(write) {
    if (busy) return;
    busy = true;
    controls();
    $('#error').textContent = '';
    $('#count').textContent = '불러오는 중';
    let warning = '';
    if (write) {
      try { await write(); }
      catch {
        warning = '요청 결과를 확인하지 못했습니다. 목록에서 변경 여부를 확인하세요.';
        if ($('dialog').open) $('#editError').textContent = warning;
      }
    }
    try { await read(); }
    catch {
      stale = true;
      $('#count').textContent = '조회 실패';
      warning += ' 목록을 갱신하지 못했습니다. 검색을 눌러 다시 확인하세요.';
    } finally {
      $('#error').textContent = warning;
      busy = false;
      controls();
    }
  }
  function search(onlySaved) {
    saved = onlySaved;
    filters = new URLSearchParams({q: $('#query').value.trim(), tag: $('#tag').value.trim()});
    if (saved) filters.set('saved', 'true');
    run();
  }
  $('#search').onsubmit = e => { e.preventDefault(); search(saved); };
  $('#saved').onclick = () => search(true);
  $('#all').onclick = () => search(false);
  function update(item, saved, tags) {
    run(async () => {
      await api('update', {id: item.id, saved, tags});
      if ($('dialog').open) $('dialog').close();
    });
  }
  $('#cancel').onclick = () => $('dialog').close();
  $('dialog').oncancel = e => { if (busy) e.preventDefault(); };
  $('#edit').onsubmit = e => {
    e.preventDefault();
    const tags = new Set($('#tags').value.split(',').map(t => t.trim()).filter(Boolean));
    if (tags.size > 20 || [...tags].some(t => t.length > 64)) {
      $('#editError').textContent = '태그는 최대 20개, 각 64자까지 입력하세요.';
      return;
    }
    update(editing, editing.saved, [...tags]);
  };
  $('#collect').onclick = () => run(async () => {
    const report = $('#report');
    report.textContent = '';
    $('#collect span').textContent = '수집 중';
    try {
      const data = await api('collect', {sources: selected().map(({id,url}) => ({id,url}))});
      report.append(el('strong', `${data.round}회차 · 신규 ${data.inserted}건 · 실패 ${data.failed}곳`));
      for (const r of data.results) {
        const detail = r.ok ? `${r.count}건 중 신규 ${r.inserted}건` : `실패${r.status ? ' · HTTP ' + r.status : ''}`;
        report.append(el('div', `${sourceName(r.id)} · ${detail}`, r.ok ? '' : 'failure'));
      }
    } finally { $('#collect span').textContent = '수집하기'; }
  });
  search(false);
})();
