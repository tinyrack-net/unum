//! Run with a dedicated loopback TEST_CDP. Synthetic local pages only.
use anyhow::{Context, Result};
use browser_hub::{Services, Session, WaitFor};
use std::{
    sync::Arc,
    time::{Duration, Instant},
};
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
};
use unum_proto::browser::{Action, Element, PageView};

const FORM: &str = r#"<!doctype html><link rel=icon href=data:,><title>Lines</title>
<label>Line <select id=line>
  <option value=a>First   line</option><option value=b>Second line</option>
  <option value=c disabled>Closed line</option>
  <optgroup label=Old disabled><option value=d>Old line</option></optgroup>
  <option value=e>Twin</option><option value=f>Twin</option>
</select></label>
<select id=bare data-v-7ba5bd90 required><option>One<option selected>Two</select>
<select id=off disabled aria-label=Off><option>One<option>Two</select>
<select id=many multiple aria-label=Many><option selected>Mon<option selected>Tue<option>Wed</select>
<select aria-label=Expiry autocomplete=cc-exp-month><option selected>hidden-month</select>
<div data-private><select aria-label=Private><option selected>hidden-choice</select></div>
<input aria-label=Note value=hidden-note><input type=password aria-label=Pass value=hidden-pass>
<input aria-label=City list=cities value=hidden-city><datalist id=cities><option>Seoul</datalist>
<button>Go</button><p id=log></p>
<script>
const line=document.querySelector('#line'), log=document.querySelector('#log'), seen=[];
// Framework bindings read the selected option in a delegated listener.
for(const type of ['input','change']) document.addEventListener(type,e=>{
  seen.push(type+':'+[...e.target.selectedOptions].map(o=>o.value));log.textContent=seen.join(' ');
});
</script>"#;
const RELOAD: &str = r#"<!doctype html><link rel=icon href=data:,><title>Reload</title>
<select aria-label=Line onchange="location.search='?line='+this.value"><option value=1>One<option value=2>Two</select>
<p id=now></p><script>
const line=new URLSearchParams(location.search).get('line')||'1';
document.querySelector('select').value=line;document.querySelector('#now').textContent='Showing '+line;
</script>"#;
/// Stores the choice and reloads, as sites without a query parameter do. `?late`
/// reloads after the selection has returned; `?slow` answers each load late.
const STORED: &str = r#"<!doctype html><link rel=icon href=data:,><title>Stored</title>
<select aria-label=Line><option value=1>One<option value=2>Two</select><p id=now></p><script>
const pick=document.querySelector('select'), line=localStorage.line||'1';
sessionStorage.loads=Number(sessionStorage.loads||0)+1;
pick.value=line;document.querySelector('#now').textContent='Showing '+line+' load '+sessionStorage.loads;
pick.addEventListener('change',()=>{
  localStorage.line=pick.value;
  if(location.search==='?late') setTimeout(()=>window.location.reload(),1500); else window.location.reload();
});
</script>"#;
const POST: &str = r#"<!doctype html><link rel=icon href=data:,><title>Post</title>
<form method=post action=/saved><select name=line aria-label=Line onchange="this.form.submit()"><option value=1>One<option value=2>Two</select>
<button formaction=/other>Other</button></form>"#;
const SLOW: &str = r#"<!doctype html><link rel=icon href=data:,><title>Slow</title>
<h1>Usage</h1><div id=v>0</div><p id=s>Loading</p><input aria-label=Note value=hidden-note>
<script>setTimeout(()=>{v.textContent='42';s.remove()},1500)</script>"#;

const NESTED: &str = r#"<!doctype html><link rel=icon href=data:,><title>Nested</title>
<div><p>Used <b><i id=v>0</i></b> GB</p></div><p id=s>Loading</p><p>Left <b>5</b> GB</p>
<script>setTimeout(()=>{v.textContent='42';s.remove()},700)</script>"#;

async fn fixture(mut stream: TcpStream) -> Result<()> {
    let mut buf = vec![0; 16384];
    let mut n = 0;
    while !buf[..n].windows(4).any(|w| w == b"\r\n\r\n") {
        let len = stream.read(&mut buf[n..]).await?;
        if len == 0 {
            return Ok(());
        }
        n += len;
    }
    let request = String::from_utf8_lossy(&buf[..n]).into_owned();
    let path = request.split_whitespace().nth(1).unwrap_or_default();
    let body = match path.split('?').next().unwrap_or_default() {
        "/stack" => {
            r#"<!doctype html><meta charset=utf-8><style>.vue-popup{position:fixed;inset:0;background:white;display:grid;place-content:center}</style>
        <select aria-label=Line onchange="document.title+='chosen'"><option>A<option>B</select>
        <script>for(let i of [2,3,1])document.body.insertAdjacentHTML('beforeend',`<div class=vue-popup data-v-123 style="z-index:${i}"><p>안내</p><button onclick="document.title+='${i}';this.parentNode.remove()">확인</button></div>`)</script>"#
        }
        "/aria" => {
            r#"<!doctype html><div role=dialog aria-modal=true><p>Review</p><button onclick="document.title='wrong'">OK</button></div>
        <button onclick="document.querySelector('p').textContent='Changed'">Change</button>"#
        }
        "/privacy" => {
            r#"<!doctype html><dialog><p>Visible</p><textarea>private-area</textarea><input value=private-input>
        <div data-private>private-data</div><p hidden>private-hidden</p><div contenteditable>private-edit</div>
        <iframe srcdoc='private-frame'></iframe><button aria-label=private-name>OK</button></dialog><script>document.querySelector('dialog').showModal()</script>"#
        }
        "/cover" => {
            r#"<!doctype html><select aria-label=Line onchange="document.title+='chosen'"><option>A<option>B</select>
        <div style="position:fixed;left:0;top:0;width:140px;height:80px;background:white">Cover</div>"#
        }
        "/busy" => {
            r#"<!doctype html><select aria-label=Line onchange="document.title+='chosen'"><option>A<option>B</select>
        <div class=spinner style="position:fixed;inset:0;background:white">Loading</div>
        <script>if(location.search)setTimeout(()=>document.querySelector('div').remove(),950)</script>"#
        }
        "/modal" => {
            r#"<!doctype html><link rel=icon href=data:,><title>Test</title>
            <button onclick="this.textContent=confirm('private-message')?'Accepted':'Cancelled'">Ask</button>
            <button onclick="confirm('one');prompt('two','private-default')">Chain</button>
            <select aria-label=Line onchange="sessionStorage.changes=Number(sessionStorage.changes||0)+1;location.reload()"><option>A<option>B</select>
            <script>if(sessionStorage.changes)setTimeout(()=>{alert('private-alert');document.title='Changes '+sessionStorage.changes},1350)</script>"#
        }
        "/leave" => {
            r#"<!doctype html><button onclick="window.onbeforeunload=e=>{e.preventDefault();e.returnValue=''}">Arm</button>"#
        }
        "/early" => {
            "<!doctype html><title>Test</title><script>prompt('private-message','private-default')</script>"
        }
        "/form" => FORM,
        "/reload" => RELOAD,
        "/stored" => {
            if path.ends_with("?slow") {
                tokio::time::sleep(Duration::from_millis(1500)).await;
            }
            STORED
        }
        "/post" => POST,
        "/slow" => SLOW,
        "/nested" => NESTED,
        "/idle" => "<!doctype html><title>Idle</title><p>Loading</p>",
        "/saved" if request.starts_with("POST ") => "<!doctype html><title>Saved</title><p>Saved</p>",
        _ => "<!doctype html><title>Unexpected</title>",
    };
    let head = format!(
        "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nCache-Control: no-store\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
        body.len()
    );
    stream.write_all(head.as_bytes()).await?;
    stream.write_all(body.as_bytes()).await?;
    Ok(())
}

struct Site {
    origin: String,
    session: Arc<Session>,
    server: tokio::task::JoinHandle<()>,
    _dir: tempfile::TempDir,
}
impl Site {
    async fn new() -> Result<Self> {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let origin = format!("http://{}", listener.local_addr()?);
        let server = tokio::spawn(async move {
            while let Ok((stream, _)) = listener.accept().await {
                tokio::spawn(fixture(stream));
            }
        });
        let dir = tempfile::tempdir()?;
        let (_, vault) = vault::Vault::open(dir.path().into(), None, None).await?;
        let vault = vault.profile(uuid::Uuid::from_u128(1));
        let session =
            Arc::new(Session::open(Arc::new(Services::new(std::env::var("TEST_CDP")?, vault))).await?);
        Ok(Self { origin, session, server, _dir: dir })
    }
    async fn open(&self, path: &str) -> Result<PageView> {
        self.session.act(Action::Navigate { url: format!("{}{path}", self.origin) }).await
    }
    /// The same path as the approved tool call.
    async fn select(&self, r: u32, value: &str) -> Result<PageView> {
        let target = self.session.select_target(r, value).await?;
        self.session.perform(Action::Select { r#ref: r, value: value.into() }, Some(r), target).await
    }
    async fn wait(&self, text: Option<&str>, gone: Option<&str>, ms: u64) -> Result<(PageView, bool)> {
        let page = self.session.target(None).await?;
        self.session.wait(page, WaitFor::new(text, gone)?, Duration::from_millis(ms)).await
    }
    async fn finish(self) {
        self.session.discard().await;
        self.server.abort();
    }
}
fn named<'a>(view: &'a PageView, name: &str) -> &'a Element {
    let found = view.elements.iter().find(|e| e.name == name && e.role != "option");
    found.unwrap_or_else(|| panic!("{name}: {:?}", view.elements))
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn options_by_label_or_value() -> Result<()> {
    let site = Site::new().await?;
    let view = site.open("/form").await?;
    let line = named(&view, "Line").r#ref;
    assert_eq!(named(&view, "Line").selected, ["First line"]);
    assert_eq!(named(&view, "Many").selected, ["Mon", "Tue"]);
    assert!(view.elements.iter().any(|e| e.role == "combobox" && e.name.is_empty() && e.selected == ["Two"]));
    // Options are controls, not text that a wait could match.
    for option in ["Second line", "Wed"] {
        assert!(!view.text.contains(option), "{}", view.text);
    }
    // Labels only for native selects outside private regions.
    for name in ["Expiry", "Private", "Note", "Pass", "City"] {
        assert!(named(&view, name).selected.is_empty(), "{name}");
    }
    assert!(!format!("{view:?}").contains("hidden-note") && !format!("{view:?}").contains("hidden-pass"));
    assert!(!format!("{view:?}").contains("hidden-city"));
    let rows = site.session.document().await?;
    let row = |id: &str| {
        let rows = rows.as_array().unwrap();
        rows.iter().find(|r| r[4]["id"] == id).unwrap_or_else(|| panic!("{id}"))[4]["selected"].clone()
    };
    assert_eq!(row("line"), "First line");
    assert_eq!(row("bare"), "Two");
    assert_eq!(row("many"), r#"["Mon","Tue"]"#);
    assert!(!rows.to_string().contains("hidden-"));

    let view = site.select(line, "Second line").await?;
    assert_eq!(named(&view, "Line").selected, ["Second line"]);
    assert!(view.text.contains("input:b change:b"), "{}", view.text);
    let view = site.select(line, "f").await?;
    assert_eq!(named(&view, "Line").selected, ["Twin"]);
    assert!(view.text.contains("input:b change:b input:f change:f"), "{}", view.text);
    let view = site.select(line, " First line ").await?;
    assert!(view.text.ends_with("input:a change:a"), "{}", view.text);
    // Choosing the current option is not a change.
    assert_eq!(site.select(line, "a").await?.text, view.text);

    let button = named(&view, "Go").r#ref;
    let note = named(&view, "Note").r#ref;
    for (r, value, error) in [
        (line, "Nowhere", "no option"),
        (line, "second line", "no option"),
        (line, "Twin", "ambiguous"),
        (line, "Closed line", "the option is disabled"),
        (line, "d", "the option is disabled"),
        (button, "Second line", "not a native select"),
        (note, "Second line", "not a native select"),
        (9999, "Second line", "stale"),
    ] {
        let e = site.select(r, value).await.unwrap_err().to_string();
        assert!(e.contains(error), "{value}: {e}");
    }
    let rows = site.session.document().await?;
    let off = rows.as_array().unwrap().iter().find(|r| r[4]["id"] == "off").context("disabled select")?[3]
        .as_u64()
        .unwrap() as u32;
    assert!(site.select(off, "Two").await.unwrap_err().to_string().contains("the select is disabled"));
    assert_eq!(site.session.act(Action::Snapshot).await?.text, view.text);

    // An approval covers one option on one unchanged control.
    let target = site.session.select_target(line, "b").await?;
    let other = Action::Select { r#ref: line, value: "e".into() };
    assert!(site.session.perform(other, Some(line), target).await.is_err());
    let target = site.session.select_target(line, "b").await?;
    site.select(line, "e").await?;
    let stale = Action::Select { r#ref: line, value: "b".into() };
    assert!(site.session.perform(stale, Some(line), target).await.is_err());
    site.finish().await;
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn change_handlers_may_load_a_page() -> Result<()> {
    let site = Site::new().await?;
    let view = site.open("/reload").await?;
    let old = named(&view, "Line").r#ref;
    let view = site.select(old, "Two").await?;
    assert!(view.text.contains("Showing 2"), "{}", view.text);
    assert_eq!(named(&view, "Line").selected, ["Two"]);
    assert_ne!(named(&view, "Line").r#ref, old);
    assert!(site.select(old, "One").await.is_err());
    // The form's own action, not that of its first button.
    let view = site.open("/post").await?;
    let line = named(&view, "Line").r#ref;
    assert!(site.session.select_target(line, "Two").await?.destination().unwrap().ends_with("/saved"));
    assert_eq!(site.select(line, "Two").await?.title, "Saved");
    site.finish().await;
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn a_change_handler_may_reload_the_same_address() -> Result<()> {
    let site = Site::new().await?;
    let view = site.open("/stored").await?;
    let line = named(&view, "Line").r#ref;
    let view = site.select(line, "Two").await?;
    assert!(view.text.contains("Showing 2 load 2"), "{}", view.text);
    assert_eq!(named(&view, "Line").selected, ["Two"]);
    let view = site.open("/stored?slow").await?;
    let line = named(&view, "Line").r#ref;
    let begin = Instant::now();
    let old = site.select(line, "One").await?;
    eprintln!("slow reload: {} after {:?}", old.text, begin.elapsed());
    let (view, matched) = site.wait(Some("Showing 1 load 4"), None, 8_000).await?;
    assert!(matched, "{}", view.text);
    site.finish().await;
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn a_page_cannot_reload_itself_after_the_selection_returned() -> Result<()> {
    let site = Site::new().await?;
    let view = site.open("/stored?late").await?;
    let view = site.select(named(&view, "Line").r#ref, "Two").await?;
    assert!(view.text.contains("Showing 1 load 1"), "{}", view.text);
    let begin = Instant::now();
    let error = site.wait(Some("Showing 2"), None, 8_000).await.unwrap_err().to_string();
    eprintln!("late reload: {error} after {:?}", begin.elapsed());
    assert!(error.contains("page changed; access required"), "{error}");
    // The blocked document request left Chromium's error page behind.
    assert_eq!(site.session.target(None).await?.url(), "chrome-error://chromewebdata/");
    assert!(begin.elapsed() < Duration::from_secs(5));
    // Opening the page again is a new approved navigation and shows the stored choice.
    let view = site.open("/stored").await?;
    assert!(view.text.contains("Showing 2 load 2"), "{}", view.text);
    site.finish().await;
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn waits_are_bounded_and_share_the_tab() -> Result<()> {
    let site = Site::new().await?;
    site.open("/slow").await?;
    let (view, matched) = site.wait(Some("Usage 42"), Some("Loading"), 10_000).await?;
    assert!(matched && view.text.contains("42") && !view.text.contains("Loading"));

    site.open("/idle").await?;
    let begin = Instant::now();
    let (view, matched) = site.wait(None, Some("Loading"), 1_000).await?;
    assert!(!matched && view.text.contains("Loading"));
    assert!((Duration::from_millis(1_000)..Duration::from_secs(6)).contains(&begin.elapsed()));
    assert!(!site.wait(Some("Done"), None, 0).await?.1);
    let extended = site.wait(Some("Loading"), None, 600_000);
    assert!(tokio::time::timeout(Duration::from_secs(5), extended).await??.1);
    let page = site.session.target(None).await?;
    let long = Duration::MAX;
    assert!(site.session.wait(page, WaitFor::new(Some("a"), None)?, long).await.is_err());

    // Field values never count, so a wait cannot confirm a guess.
    site.open("/slow").await?;
    assert!(!site.wait(Some("hidden-note"), None, 500).await?.1);

    // The viewer's lock stays available throughout.
    site.open("/idle").await?;
    let session = site.session.clone();
    let page = session.target(None).await?;
    let wanted = WaitFor::new(Some("Done"), None)?;
    let waiting = tokio::spawn(async move { session.wait(page, wanted, Duration::from_secs(20)).await });
    for _ in 0..5 {
        tokio::time::timeout(Duration::from_secs(3), site.session.preview()).await??;
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    assert!(!waiting.is_finished());
    // Stopping the turn drops the future.
    waiting.abort();
    assert!(waiting.await.unwrap_err().is_cancelled());
    tokio::time::timeout(Duration::from_secs(3), site.session.act(Action::Snapshot)).await??;

    // Taking control and closing both end a wait early.
    for close in [false, true] {
        let tab = Arc::new(site.session.sibling().await?);
        tab.act(Action::Navigate { url: format!("{}/idle", site.origin) }).await?;
        let page = tab.target(None).await?;
        let session = tab.clone();
        let wanted = WaitFor::new(Some("Done"), None)?;
        let waiting = tokio::spawn(async move { session.wait(page, wanted, Duration::from_secs(20)).await });
        tokio::time::sleep(Duration::from_millis(600)).await;
        if close {
            tokio::time::timeout(Duration::from_secs(5), tab.discard()).await?;
        } else {
            tokio::time::timeout(Duration::from_secs(5), tab.handoff()).await??;
        }
        let error = tokio::time::timeout(Duration::from_secs(3), waiting).await??.err().context("ended")?;
        let expected = if close { "browser closed" } else { "the user has browser control" };
        assert!(error.to_string().contains(expected), "{error}");
        tab.discard().await;
    }
    site.finish().await;
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn text_keeps_the_reading_order_of_nested_tags() -> Result<()> {
    let site = Site::new().await?;
    site.open("/nested").await?;
    let (view, matched) = site.wait(Some("Used 42 GB"), Some("Loading"), 8000).await?;
    let text = view.text.split_whitespace().collect::<Vec<_>>().join(" ");
    site.finish().await;
    assert!(matched, "{text}");
    assert_eq!(text, "Used 42 GB Left 5 GB");
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn dialog_delayed_after_same_address_reload_interrupts_wait() -> Result<()> {
    let site = Site::new().await?;
    let session = &site.session;
    let view = site.open("/modal").await?;
    site.select(named(&view, "Line").r#ref, "B").await?;
    let result = tokio::time::timeout(Duration::from_secs(4), site.wait(Some("never"), None, 30000)).await?;
    assert!(result.is_err());
    let dialog = session.dialog().context("missing reload alert")?;
    assert_eq!(dialog.kind, "alert");
    assert_eq!(session.dialog_revision(), 1);
    assert_eq!(session.agent_url().await?, format!("{}/modal", site.origin));
    let after = session.answer_dialog(dialog.id, false).await?;
    assert_eq!(after.title, "Changes 1");
    assert_eq!(session.last_dialog(), Some(dialog.clone()));
    assert!(session.dialog().is_none());
    assert!(session.answer_dialog(dialog.id, false).await.is_err());
    site.finish().await;
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn dialog_stops_navigation_and_click_and_never_crosses_tabs() -> Result<()> {
    let site = Site::new().await?;
    let session = &site.session;
    let view = site.open("/modal?private-path").await?;
    let sibling = session.sibling().await?;
    let short = Duration::from_secs(4);
    assert!(
        tokio::time::timeout(short, sibling.act(Action::Navigate { url: format!("{}/early", site.origin) }))
            .await?
            .is_err()
    );
    let prompt = sibling.dialog().context("missing load prompt")?;
    assert_eq!(prompt.kind, "prompt");
    assert!(sibling.answer_dialog(prompt.id, true).await.is_err());
    for label in ["Ask", "Chain"] {
        let r = named(&view, label).r#ref;
        let target = session.target(Some(r)).await?;
        let clicked =
            tokio::time::timeout(short, session.perform(Action::Click { r#ref: r }, Some(r), target)).await?;
        assert!(clicked.is_err());
        let d = session.dialog().context("missing click dialog")?;
        assert_eq!(d.kind, "confirm");
        assert_eq!(d.origin, site.origin);
        assert!(!format!("{d:?} {clicked:?}").contains("private-"));
        assert!(session.answer_dialog(prompt.id, false).await.is_err());
        assert!(sibling.answer_dialog(d.id, true).await.is_err());
        assert!(tokio::time::timeout(short, session.act(Action::Snapshot)).await?.is_err());
        let result = tokio::time::timeout(short, session.answer_dialog(d.id, false)).await?;
        if label == "Ask" {
            named(&result?, "Cancelled");
        } else {
            assert!(result.is_err());
            let next = session.dialog().context("missing chained prompt")?;
            assert_eq!(next.kind, "prompt");
            assert_eq!(session.dialog_revision(), 3);
            assert!(session.answer_dialog(d.id, true).await.is_err());
            assert_eq!(session.dialog(), Some(next));
        }
    }
    assert_eq!(sibling.dialog(), Some(prompt));
    tokio::time::timeout(short, sibling.close_saved()).await??;
    assert!(sibling.dialog().is_none());
    tokio::time::timeout(short, session.discard()).await?;
    assert!(session.dialog().is_none());
    site.finish().await;
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn dialog_beforeunload_does_not_approve_navigation() -> Result<()> {
    let site = Site::new().await?;
    let view = site.open("/leave").await?;
    let session = &site.session;
    session.act(Action::Click { r#ref: named(&view, "Arm").r#ref }).await?;
    assert!(tokio::time::timeout(Duration::from_secs(4), site.open("/idle")).await?.is_err());
    let d = session.dialog().context("missing beforeunload")?;
    assert_eq!(d.kind, "beforeunload");
    assert_eq!(session.agent_url().await?, format!("{}/leave", site.origin));
    session.answer_dialog(d.id, false).await?;
    assert_eq!(session.agent_url().await?, format!("{}/leave", site.origin));
    site.finish().await;
    Ok(())
}

#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn dom_blocker_stack() -> Result<()> {
    let site = Site::new().await?;
    let s = &site.session;
    let view = site.open("/stack").await?;
    let line = named(&view, "Line").r#ref;
    let error = site.select(line, "B").await.err().unwrap();
    assert!(error.is::<browser_hub::Obscured>(), "{error}");
    for count in (1..=3).rev() {
        let layers = s.blockers().await?;
        assert_eq!(layers.len(), count, "{layers:?}");
        let top = &layers[0];
        assert_eq!(top.message, "안내", "{layers:?}");
        assert_eq!(top.actions.len(), 1, "{layers:?}");
        assert_eq!(top.actions[0].label, "확인");
        let r = top.actions[0].r#ref;
        assert!(view.elements.iter().any(|a| a.r#ref == r && a.name == "확인"));
        for lower in &layers[1..] {
            assert_ne!(lower.id, top.id);
            assert!(lower.actions.is_empty());
            assert!(s.blocker_target(lower.id, r).await.is_err());
        }
        let t = s.blocker_target(top.id, r).await?;
        s.perform(Action::Click { r#ref: r }, Some(r), t).await?;
        assert!(s.blocker_target(top.id, r).await.is_err());
    }
    assert!(s.blockers().await?.is_empty());
    assert_eq!(site.select(line, "B").await?.title, "321chosen");
    site.finish().await;
    Ok(())
}
#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn dom_blocker_review_privacy_navigation() -> Result<()> {
    let site = Site::new().await?;
    let s = &site.session;
    site.open("/privacy").await?;
    let layers = s.blockers().await?;
    assert_eq!(layers[0].kind, "modal");
    assert_eq!(layers[0].message, "Visible");
    assert!(!format!("{layers:?}").contains("private"));
    let view = site.open("/aria").await?;
    let top = s.blockers().await?.remove(0);
    let r = top.actions[0].r#ref;
    let target = s.blocker_target(top.id, r).await?;
    let change = named(&view, "Change").r#ref;
    let t = s.target(Some(change)).await?.require_clear();
    assert!(
        s.perform(Action::Click { r#ref: change }, Some(change), t)
            .await
            .err()
            .unwrap()
            .is::<browser_hub::Obscured>()
    );
    let t = s.target(Some(change)).await?;
    s.perform(Action::Click { r#ref: change }, Some(change), t).await?;
    assert!(s.perform(Action::Click { r#ref: r }, Some(r), target).await.is_err());
    let changed = s.blockers().await?.remove(0);
    assert_ne!(top.id, changed.id);
    assert_eq!(changed.message, "Changed");
    site.open("/aria").await?;
    let next = s.blockers().await?.remove(0);
    assert_ne!(top.id, next.id);
    assert!(s.blocker_target(top.id, next.actions[0].r#ref).await.is_err());
    site.finish().await;
    Ok(())
}
#[tokio::test]
#[ignore = "dedicated TEST_CDP"]
async fn dom_blocker_wait_and_hit() -> Result<()> {
    let site = Site::new().await?;
    let s = &site.session;
    for (path, kind) in [("/cover", "overlay"), ("/busy", "loading")] {
        let view = site.open(path).await?;
        let error = site.select(named(&view, "Line").r#ref, "B").await.err().unwrap();
        assert!(error.is::<browser_hub::Obscured>(), "{error}");
        let top = s.blockers().await?.remove(0);
        assert_eq!(top.kind, kind);
        assert!(top.blocking);
        let (view, matched) = s
            .wait(s.target(None).await?, WaitFor::with_clear(None, None, true)?, Duration::from_millis(100))
            .await?;
        assert!(!matched);
        assert!(view.title.is_empty());
    }
    let view = site.open("/busy?transient").await?;
    assert_eq!(site.select(named(&view, "Line").r#ref, "B").await?.title, "chosen");
    let (_, matched) = s
        .wait(
            s.target(None).await?,
            WaitFor::with_clear(None, Some("Loading"), true)?,
            Duration::from_secs(1),
        )
        .await?;
    assert!(matched);
    site.finish().await;
    Ok(())
}
