use serde_json::{Value, json};
#[test]
fn virtual_modules_only() {
    for (path, ok) in [
        ("../lib.js", true),
        ("../../lib.js", false),
        ("/lib.js", false),
        ("node:fs", false),
        ("https://example.org/lib.js", false),
        ("./missing.js", false),
    ] {
        let req = json!({"code":"return (await import('./tools/main.js')).default(args)","args":41,"modules":{"tools/main.js":format!("import {{inc}} from '{path}'; export default inc"),"lib.js":"export const inc=x=>x+1"}});
        let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |_| panic!());
        if ok {
            assert_eq!(out.result, json!(42), "{:?}", out.error);
        } else {
            assert!(out.error.is_some(), "{path}");
        }
    }
}
fn run(code: &str) -> Value {
    run_tests(code, "")
}
fn run_tests(code: &str, tests: &str) -> Value {
    let req = json!({"code":code,"tests":tests,"inputs":{"a":"ok"},"responses":{"https://example.org/":{"status":200,"body":"42"}}});
    serde_json::to_value(unum_runtime::run(serde_json::from_value(req).unwrap(), |_| {
        panic!("unexpected host call")
    }))
    .unwrap()
}
#[test]
fn isolated_js() {
    let o = run(
        r#"const x=await (await fetch('https://example.org/')).json();await files.writeText('b',await files.readText('a'));await storage.set('x',x);return [typeof process,typeof require,typeof Deno,x]"#,
    );
    let v = o;
    assert_eq!(v["result"], json!(["undefined", "undefined", "undefined", 42]));
    assert_eq!(v["files"]["b"], "ok");
    assert_eq!(v["storage"]["x"], 42);
}
#[test]
fn denies_ambient_access() {
    for code in ["await files.readText('private')", "await fetch('https://not-approved.example/')"] {
        let out = run(code);
        let v = out;
        assert!(v["error"].as_str().unwrap().contains("Missing"));
    }
}

#[test]
fn active_timeout_is_a_native_fault() {
    let mut req: unum_proto::runtime::Execution =
        serde_json::from_value(json!({"code":"while(true){}"})).unwrap();
    assert_eq!(req.policy.active_seconds, 30);
    req.policy.active_seconds = 1;
    let out = unum_runtime::run(req, |_| panic!());
    let fault = out.fault.unwrap();
    assert_eq!(fault.code, "RUNTIME_TIMEOUT");
    assert_eq!(fault.unit.as_deref(), Some("ms"));
    assert_eq!(fault.limit, Some(1000));
    assert!(fault.actual.unwrap() > 1000);
    assert!(out.error.unwrap().contains("RUNTIME_TIMEOUT"));
    assert_eq!(run("return 7")["result"], 7);
}
#[test]
fn test_report() {
    let out = run_tests(
        "console.debug({x:4});await files.writeText('out','preview');return 4;",
        "test('bad',()=>assert(false,'wrong'));test('good',async()=>assert(await files.readText('out')==='preview'&&result===4));",
    );
    let v = out;
    assert!(v["tests"][0]["error"].as_str().unwrap().contains("wrong"));
    assert_eq!(v["tests"][1]["name"], "good");
    assert!(v["tests"][1]["error"].is_null());
    assert_eq!(v["trace"], json!(["write out", "read out"]));
}

#[test]
fn rejects_type_annotations() {
    assert!(run("const n: number = 1; return n")["error"].is_string());
}

#[test]
fn fresh_globals() {
    run("globalThis.leftover = 42;");
    assert_eq!(run("return typeof globalThis.leftover")["result"], "undefined");
}

#[test]
fn expanded_heap_and_output() {
    assert_eq!(run("return new Uint8Array(48*1024*1024).byteLength")["result"], 48 * 1024 * 1024);
    assert_eq!(run("return 'a'.repeat(1500000)")["result"].as_str().unwrap().len(), 1500000);
    let out = run("return 'a'.repeat(4194304)");
    let msg = out["error"].as_str().unwrap();
    assert!(msg.contains("RUNTIME_OUTPUT_LIMIT") && out["fault"]["limit"] == 4194304, "{msg}");
    let out = run("return new ArrayBuffer(300*1024*1024)");
    let msg = out["error"].as_str().unwrap();
    assert!(msg.contains("allocated_after_error_bytes=") && msg.contains("limit_bytes=268435456"), "{msg}");
}

#[test]
fn custom_heap_limit_is_used_in_diagnostics() {
    let mut req: unum_proto::runtime::Execution =
        serde_json::from_value(json!({"code":"return new ArrayBuffer(48*1024*1024)"})).unwrap();
    req.policy.heap_mib = 32;
    let out = unum_runtime::run(req, |_| panic!());
    assert!(out.fault.is_none());
    let msg = out.error.unwrap();
    assert!(msg.contains("allocated_after_error_bytes=") && msg.contains("limit_bytes=33554432"), "{msg}");
}

#[test]
fn fetch_recovers_between_feeds_without_retry_or_extra_cancel() {
    use unum_proto::runtime::Frame;

    for (code, stage, outcome, name) in [
        ("FETCH_TRANSPORT", "connect", "not_sent", "TypeError"),
        ("FETCH_TIMEOUT", "headers", "unknown", "TimeoutError"),
        ("FETCH_READ_INTERRUPTED", "body", "response_received", "TypeError"),
    ] {
        let req = json!({"live":true,"code":r#"
          const results = [];
          const ctrl = new AbortController();
          for (const feed of ['first', 'middle', 'last']) {
            try {
              const r = await fetch('https://example.org/' + feed, {stream: feed === 'middle', signal: ctrl.signal});
              results.push(await r.json());
            } catch (e) {
              results.push([e.name, e instanceof TypeError, e.code, e.category, e.stage, e.message,
                e.retryable, e.outcome, 'detail' in e]);
            }
          }
          ctrl.abort();
          return results;
        "#});
        let failure = json!({"fetch_error":{
            "code":code,"category":"network","stage":stage,"message":"Feed unavailable",
            "retryable":false,"outcome":outcome,"detail":"internal"
        }});
        let next = std::cell::Cell::new(0);
        let out = unum_runtime::run(serde_json::from_value(req).unwrap(), move |frame| {
            let step = next.get();
            next.set(step + 1);
            let reply = match (step, frame) {
                (0, Frame::Fetch(f)) if f.url.ends_with("/first") => json!({"status":200,"body":"1"}),
                (1, Frame::Fetch(f)) if f.url.ends_with("/middle") && stage == "body" => {
                    json!({"status":200,"stream":4})
                }
                (1, Frame::Fetch(f)) if f.url.ends_with("/middle") => failure.clone(),
                (2, Frame::Body { id: 4, cancel: false }) => failure.clone(),
                (2 | 3, Frame::Fetch(f)) if f.url.ends_with("/last") => json!({"status":200,"body":"3"}),
                _ => panic!("unexpected frame at step {step}"),
            };
            Some(reply.to_string())
        });
        assert_eq!(out.error, None);
        let expected = json!([
            name,
            name == "TypeError",
            code,
            "network",
            stage,
            "Feed unavailable",
            false,
            outcome,
            false
        ]);
        assert_eq!(out.result, json!([1, expected, 3]));
    }
}

#[test]
fn fetch_http_error_status_and_tool_values_are_data() {
    use unum_proto::runtime::Frame;

    let req = json!({"live":true,"code":r#"
      const r = await fetch('https://example.org/');
      const tool = await tools.call('test');
      return [r instanceof Response, r.status, r.ok, await r.json(), tool.fetch_error.code];
    "#});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |frame| {
        let reply = match frame {
            Frame::Fetch(_) => json!({"status":413,"body":"{\"limit\":1}"}),
            Frame::Tool { .. } => json!({"value":{"fetch_error":{"code":"FETCH_TIMEOUT"}}}),
            _ => panic!("unexpected frame"),
        };
        Some(reply.to_string())
    });
    assert_eq!(out.error, None);
    assert_eq!(out.result, json!([true, 413, false, {"limit":1}, "FETCH_TIMEOUT"]));
}

#[test]
fn fetch_stream_pulls_on_demand_and_cancels() {
    use std::{cell::RefCell, rc::Rc};
    use unum_proto::runtime::Frame;

    let req = json!({"live":true,"code":r#"
      const url = 'https://example.org/';
      const next = signal => fetch(url, {stream:true, signal});
      const response = await next();
      const reader = response.body.getReader();
      try { response.clone(); throw Error('unexpected clone'); }
      catch (e) { if (!(e instanceof TypeError)) throw e; }
      const before = [response.bodyUsed, response.body.locked, await response.bytes().catch(e=>e.name)];
      reader.releaseLock();
      const released = await reader.read().catch(e=>e.name);
      for await (const chunk of response.body) {
        if (chunk[0] !== 65) throw Error('wrong chunk');
        break;
      }
      const other = await next();
      const r = other.body.getReader();
      await r.cancel();
      await r.cancel();
      const ctrl = new AbortController();
      const aborted = await next(ctrl.signal);
      ctrl.abort();
      const reason = await aborted.text().catch(e=>e.name);
      const empty = await fetch(url,{method:'HEAD',stream:true});
      return [before,released,response.bodyUsed,response.body.locked,await response.text().catch(e=>e.name),
        other.bodyUsed,(await r.read()).done,reason,empty.body,await empty.text(),empty.bodyUsed];
    "#});
    let calls = Rc::new(RefCell::new(Vec::new()));
    let log = calls.clone();
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), move |frame| {
        let mut log = log.borrow_mut();
        let reply = match frame {
            Frame::Fetch(f) => {
                assert!(f.stream);
                log.push(f.method.clone());
                if f.method == "HEAD" { json!({"status":200}) } else { json!({"status":200,"stream":7}) }
            }
            Frame::Body { id: 7, cancel } => {
                log.push(if cancel { "cancel" } else { "read" }.to_owned());
                json!({"done":cancel,"chunk":"QQ=="})
            }
            _ => panic!("unexpected call"),
        };
        Some(reply.to_string())
    });
    assert_eq!(out.error, None);
    assert_eq!(
        out.result,
        json!([
            [false, true, "TypeError"],
            "TypeError",
            true,
            false,
            "TypeError",
            true,
            true,
            "AbortError",
            null,
            "",
            false
        ])
    );
    assert_eq!(*calls.borrow(), ["GET", "read", "cancel", "GET", "cancel", "GET", "cancel", "HEAD"]);
}

#[test]
fn fetch_stream_decodes_split_utf8_only_after_collection() {
    use std::cell::Cell;
    use unum_proto::runtime::Frame;

    let req = json!({"live":true,"code":r#"
      const req = new Request('https://example.org/', {stream:true});
      const first = await fetch(req.clone());
      const text = first.json();
      const used = first.bodyUsed;
      const value = await text;
      const second = await fetch(req);
      const bytes = new Uint8Array(await second.arrayBuffer());
      return [value,used,[...bytes],first.body.locked,second.bodyUsed];
    "#});
    let index = Cell::new(0);
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), move |frame| {
        let reply = match frame {
            Frame::Fetch(f) if f.stream => json!({"status":200,"stream":9}),
            Frame::Body { id: 9, cancel: false } => {
                // Quoted U+2713, split after the first byte of the check mark.
                let part = index.get();
                index.set((part + 1) % 3);
                json!({"done":part==2,"chunk":(["IuI=","nJMi",""][part])})
            }
            _ => panic!("unexpected call"),
        };
        Some(reply.to_string())
    });
    assert_eq!(out.error, None);
    assert_eq!(out.result, json!(["\u{2713}", true, [34, 226, 156, 147, 34], false, true]));
}

#[test]
fn fetch_stream_uses_dry_run_fixture() {
    let out = run(r#"const url = 'https://example.org/';
        const a = await fetch(url,{stream:true});
        const b = await fetch(url,{stream:true});
        await b.body.cancel();
        return [[...await a.bytes()],b.bodyUsed,(await b.body.getReader().read()).done,
          await (await fetch(url)).clone().json()];"#);
    assert_eq!(out["result"], json!([[52, 50], true, true, 42]), "{out}");
}

#[test]
fn stream_decoder_keeps_partial_scalars_and_resets_after_flush() {
    let out = run(
        r#"const decode=parts=>{const d=new TextDecoder();return parts.map(p=>d.decode(new Uint8Array(p),{stream:true})).join('')+d.decode()};
    const d=new TextDecoder();const bom=new Uint8Array([239,187,191,65]);
    return [decode([[239],[187],[191,237],[149],[156,240,159],[140,141]]),decode([[226,156]]),d.decode(bom),d.decode(bom)]"#,
    );
    assert_eq!(out["result"], json!(["한🌍", "�", "A", "A"]), "{out}");
}

#[test]
fn standard_fetch_response_and_encoding_streams() {
    let out = run(r#"
      const r=await fetch('https://example.org/');
      const c=r.clone();
      const [a,b]=await Promise.all([r.text(),c.json()]);
      const source=new ReadableStream({start(c){c.enqueue('한'); c.enqueue('🌍'); c.close();}});
      const bytes=source.pipeThrough(new TextEncoderStream());
      const strings=bytes.pipeThrough(new TextDecoderStream());
      const parts=[];await strings.pipeTo(new WritableStream({write(chunk){parts.push(chunk)}}));
      const d=new Uint8Array(4);const res=new TextEncoder().encodeInto('가나',d);
      return [a,b,parts.join(''),res.read,res.written,new TextDecoder().decode(d.subarray(0,3)),r.bodyUsed];
    "#);
    assert_eq!(out["result"], json!(["42", 42, "한🌍", 1, 3, "가", true]), "{out}");
}

#[test]
fn response_clone_isolates_mutable_bytes_and_keeps_the_origin_single_use() {
    let output = run(r#"
      const r=new Response(new Uint8Array([1,2,3]));const copy=r.clone();
      const reader=r.body.getReader();const a=await reader.read();a.value[0]=99;
      reader.releaseLock();
      const before=copy.bodyUsed;const bytes=await copy.bytes();
      return [before,...bytes,r.bodyUsed,await copy.text().catch(e=>e.name)];
    "#);
    assert_eq!(output["result"], json!([false, 1, 2, 3, true, "TypeError"]), "{output}");
}
