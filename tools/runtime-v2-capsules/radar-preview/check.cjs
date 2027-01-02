// PROBE_PLAYWRIGHT may point at an already installed playwright-core package.
const {chromium} = require(process.env.PROBE_PLAYWRIGHT || 'playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const local = file => path.resolve(__dirname, file);
const radar = Object.fromEntries(['html','css','js'].map(ext => [ext, fs.readFileSync(local('../radar/public/app.' + ext),'utf8')]));
const ledgerRoot = local('../../../examples/capsules/ledger/public');
const asset = name => fs.readFileSync(path.join(ledgerRoot,name),'utf8');
const ledger = {
  html:asset('app.html'), css:asset('app.css'), js:asset('app.js'),
  assets:{'lib/theme.css':asset('lib/theme.css'), 'lib/expenses.js':asset('lib/expenses.js')},
};
async function check(browser, width, height, colorScheme, name) {
  const ctx = await browser.newContext({viewport:{width,height}, colorScheme, offline:true, locale:'ko-KR'});
  const page = await ctx.newPage();
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  page.on('request', r => errors.push(r.url()));
  page.setDefaultTimeout(4000);
  await page.setContent('<style>body{margin:0;color-scheme:light dark}iframe{border:0;width:100%;height:100%;position:fixed}</style><iframe></iframe>');
  await page.addScriptTag({path:local('../../../app/web/capsule_host.js')});
  await page.evaluate(({bundle,name}) => {
    const items = [
      ['flutter','프레임 지연을 줄이는 렌더링 전략','프로파일링 도구로 화면 전환 시 발생하는 병목을 찾고, 불필요한 위젯 빌드를 줄이는 방법을 소개합니다.'],
      ['k8s','클러스터 업그레이드 전 확인할 세 가지','테스트 환경에서 노드 교체와 파드 재배치를 점검하는 순서입니다.'],
      ['github','코드 리뷰 대기 시간을 줄이는 작은 습관','변경 범위를 나누고 리뷰 요청에 테스트 결과를 담아 팀의 피드백을 앞당깁니다.'],
      ['geek','로컬 우선 도구를 만드는 법','오프라인 편집과 동기화 설계를 살펴봅니다.'],
    ].map(([source,title,summary],i)=>({id:String(i),source,title,summary,link:`https://example.invalid/${i}`}));

    window.posts = [];
    window.unumMountCapsule(document.querySelector('iframe'), JSON.stringify(bundle), async raw => {
      const [,method,path,body,type] = JSON.parse(raw);
      const reply = (o,status=200) => JSON.stringify([status,'application/json',JSON.stringify(o)]);
      if (method !== 'POST' || type !== 'application/json') throw Error('unexpected operation');
      const data = JSON.parse(body);
      posts.push(data);
      if (name === 'ledger' && path === '/api/expenses') {
        return reply({items:data.items,total:data.items.reduce((n,item)=>n+item.amount,0)});
      }
      if (name !== 'radar' || path !== '/api/collect') throw Error('unexpected endpoint');
      if (posts.length === 3) return reply({ok:false},503);
      const results = data.sources.map(({id})=>({id,ok:true,count:1}));
      if (posts.length === 2) Object.assign(results[0],{ok:false,count:0,status:503});
      return reply({ok:true,items:items.filter(item=>results.some(r=>r.ok && r.id===item.source)),
        failed:results.filter(r=>!r.ok).length,results});
    }, () => {throw Error('guest stopped')});
  }, {bundle:name==='radar'?radar:ledger,name});
  const f = page.frameLocator('iframe');
  const get = s => f.locator(s);
  const click = s => get(s).first().click();
  const wait = text => f.getByText(text,{exact:true}).first().waitFor();
  const capture = async () => {
    assert.equal(await get('body').evaluate(el=>el.scrollWidth<=innerWidth),true);
    const file = `${name}-${width}-${colorScheme}.png`;
    await page.screenshot({path:local('../../../target/stateless-examples/'+file)});
  };
  if (name === 'radar') {
    await wait('0건');
    await click('#collect'); await wait('4건');
    await capture();
    await get('#query').fill('클러스터'); await wait('1건');
    await get('#query').fill('동기화'); await wait('로컬 우선 도구를 만드는 법');
    await get('#query').fill('없는글'); await wait('조건에 맞는 글이 없습니다.');
    await get('#query').fill(''); await wait('4건');
    assert.equal(await page.evaluate(()=>posts.length),1);
    if(width<=700) await click('#sources summary');
    await click('#choices input'); await click('#collect'); await wait('Kubernetes · 실패 · HTTP 503');
    await wait('2건');
    assert.deepEqual(await page.evaluate(()=>posts[1].sources.map(x=>x.id)),['k8s','github','geek']);
    await click('#collect'); await wait('수집에 실패했습니다. 다시 시도하세요.');
    assert.equal(await get('article').count(),0);
  } else {
    await wait('0원');
    for (const [item, amount] of [['버스','1500'], ['점심','9500'], ['커피','4200']]) {
      await click('#add'); await get('#item').fill(item); await get('#amount').fill(amount);
      await click('#save'); await wait(item);
    }
    await wait('15,200원');
    assert.deepEqual(await page.evaluate(()=>posts.map(p=>p.items.length)),[1,2,3]);
    await capture();
  }
  assert.deepEqual(errors,[]);
  console.log('PASS',width,height,colorScheme,name,'no network');
  await ctx.close();
}
(async()=>{
  const browser = await chromium.launch();
  try {
    for(const name of ['radar','ledger']) for(const dark of [false,true]) {
      await check(browser,1280,960,dark?'dark':'light',name);
      await check(browser,390,844,dark?'dark':'light',name);
    }
  } finally { await browser.close(); }
})();
