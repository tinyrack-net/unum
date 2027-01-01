// PROBE_PLAYWRIGHT may point at an already installed playwright-core package.
const {chromium} = require(process.env.PROBE_PLAYWRIGHT || 'playwright');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');
const local = file => path.resolve(__dirname, file);
const bundle = Object.fromEntries(['html','css','js'].map(ext => [ext, fs.readFileSync(local('../radar/public/app.' + ext),'utf8')]));
async function check(browser, width, height, colorScheme, capture) {
  const ctx = await browser.newContext({viewport:{width,height}, colorScheme, offline:true, locale:'ko-KR'});
  const page = await ctx.newPage();
  const errors = [];
  page.on('pageerror', e => errors.push(e.message));
  page.on('request', r => errors.push(r.url()));
  page.setDefaultTimeout(4000);
  await page.setContent('<style>body{margin:0;color-scheme:light dark}iframe{border:0;width:100%;height:100%;position:fixed}</style><iframe></iframe>');
  await page.addScriptTag({path:local('../../../app/web/pod_host.js')});
  await page.evaluate(bundle => {
    const items = [
      ['flutter','프레임 지연을 줄이는 렌더링 전략','프로파일링 도구로 화면 전환 시 발생하는 병목을 찾고, 불필요한 위젯 빌드를 줄이는 방법을 소개합니다.',true,['모바일','성능']],
      ['k8s','클러스터 업그레이드 전 확인할 세 가지','테스트 환경에서 노드 교체와 파드 재배치를 점검하는 순서입니다.',false,['인프라']],
      ['github','코드 리뷰 대기 시간을 줄이는 작은 습관','변경 범위를 나누고 리뷰 요청에 테스트 결과를 담아 팀의 피드백을 앞당깁니다.',false,[]],
      ['geek','로컬 우선 도구를 만드는 법','오프라인 편집과 동기화 설계를 살펴봅니다.',true,['도구']],
    ].map(([source,title,summary,saved,tags],i)=>({id:String(i),source,title,summary,saved,tags,link:`https://example.invalid/${i}`}));
    let round = 3;
    window.posts = [];
    window.unumMountPod(document.querySelector('iframe'), JSON.stringify(bundle), async raw => {
      const [,method,path,body,type] = JSON.parse(raw);
      const {pathname,searchParams:p} = new URL(path,'https://fixture.invalid');
      const reply = (o,status=200) => JSON.stringify([status,'application/json',JSON.stringify(o)]);
      if (method === 'GET' && pathname === '/api/search') {
        if (p.get('q') === '오류') return reply({ok:false},503);
        return reply({ok:true,round,items:items.filter(i => (!p.get('saved') || i.saved) && (!p.get('tag') || i.tags.includes(p.get('tag'))) && (i.title+i.summary).includes(p.get('q')))});
      }
      if (method !== 'POST' || type !== 'application/json') throw Error('unexpected operation');
      const data = JSON.parse(body);
      posts.push(data);
      if (pathname === '/api/update') {
        if (data.tags.includes('실패')) return reply({ok:false},409);
        const item = items.find(i=>i.id===data.id);
        return reply({ok:true,item:Object.assign(item,data)});
      }
      if (pathname !== '/api/collect') throw Error('unexpected endpoint');
      return reply({ok:true,round:++round,inserted:0,failed:1,results:data.sources.map(({id},i)=>({id,ok:i!==0,status:i?200:503,count:i?1:0,bytes:i?123:0,inserted:0}))});
    }, () => {throw Error('guest stopped')});
  }, bundle);
  const f = page.frameLocator('iframe');
  const get = s => f.locator(s);
  const click = s => get(s).first().click();
  const wait = text => f.getByText(text,{exact:true}).first().waitFor();
  await wait('4건');
  assert.equal(await get('body').evaluate(el=>el.scrollWidth<=innerWidth),true);
  if (capture) await page.screenshot({path:local(width>700?'desktop.png':'mobile.png')});
  await click('#saved'); await wait('2건');
  await click('.bookmark'); await wait('1건');
  await click('#all'); await wait('4건');
  await click('.actions button:not(.chip)'); await get('#tags').fill('새태그, 성능, 새태그'); await click('#edit .primary');
  await wait('#새태그'); await click('.chip'); await wait('1건');
  await get('#tag').fill(''); await get('#query').fill('클러스터'); await click('#search button'); await wait('클러스터 업그레이드 전 확인할 세 가지');
  await get('#query').fill('없는글'); await click('#search button'); await wait('조건에 맞는 글이 없습니다.');
  await get('#query').fill('오류'); await click('#search button'); await wait('조회 실패');
  await get('#query').fill(''); await click('#search button'); await wait('4건');
  if(width<=700) await click('#sources summary');
  await click('#choices input'); await click('#collect'); await wait('4회차'); await wait('Kubernetes · 실패 · HTTP 503');
  await click('.actions button:not(.chip)'); await get('#tags').fill('실패'); await click('#edit .primary'); await get('#editError').waitFor(); await click('#cancel');
  await wait('4건');
  const posts = await page.evaluate(()=>window.posts);
  assert.equal(posts.length,4);
  assert.deepEqual(posts[1],{id:'0',saved:false,tags:['새태그','성능']});
  assert.deepEqual(posts[2].sources.map(x=>x.id),['k8s','github','geek']);
  assert.deepEqual(errors,[]);
  console.log('PASS',width,height,colorScheme,'4 POSTs, no network');
  await ctx.close();
}
(async()=>{
  const browser = await chromium.launch();
  try {
    for(const dark of [false,true]) {
      await check(browser,1280,960,dark?'dark':'light',!dark);
      await check(browser,390,844,dark?'dark':'light',dark);
    }
  } finally { await browser.close(); }
})();
