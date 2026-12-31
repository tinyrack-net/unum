use serde_json::json;
use unum_proto::runtime::Frame;

#[test]
fn expressions_and_fetch_metadata() {
    let req = json!({"live": true,"code":r#"
      const token = vault.ref('demo','token');
      for (const convert of [String, JSON.stringify]) {
        try { convert(token); } catch (e) { if (e instanceof TypeError) continue; }
        throw Error('Unexpected conversion');
      }
      const headers = new Headers([['X-Plain',' a '],['x-plain','b']]);
      headers.set('X-Key',vault.compose`Basic ${vault.base64(token)}`);
      const req = vault.sign(new Request('https://example.invalid', {
        method:'post',headers,redirect:'error', signal:AbortSignal.timeout(10000),
        body:vault.json({items:[true,42,vault.encodeURIComponent(vault.base64url(token))]})
      }),{type:'aws-sigv4',credential:'aws'});
      const r = await fetch(req.clone(), {credentials:{bogus:'ignored'}});
      const clone = r.clone();
      const buf = await r.arrayBuffer();
      return [r instanceof Response,r.status,r.statusText,r.ok,r.url,r.redirected,r.headers.get('X-ID'),
        [...new Uint8Array(buf)], [...await clone.bytes()],r.bodyUsed,await r.text().catch(e=>e.name)];
    "#});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |frame| {
        let Frame::Fetch(f) = frame else { panic!("unexpected call") };
        let token = json!({"ref":"demo","field":"token"});
        assert_eq!(f.headers["x-plain"], "a, b");
        assert_eq!(f.headers["content-type"], "application/json");
        assert_eq!(f.secret_headers["x-key"], json!({"concat":["Basic ",{"base64":token},""]}));
        assert_eq!(
            f.secret_body.unwrap(),
            json!({"json":{"object":{"items":[true,42,{"encodeURIComponent":{"base64url":token}}]}}})
        );
        assert!(f.body.is_none() && f.credentials.is_empty() && f.binary);
        assert_eq!(f.redirect, "error");
        assert_eq!(f.sign.as_deref(), Some("aws"));
        assert!(matches!(f.timeout_ms, Some(1..=10000)));
        Some(json!({"status":409,"status_text":"Conflict","body":"AP8=","binary":true,"url":"https://example.invalid/next","redirected":true,"headers":{"x-id":"test"}}).to_string())
    });
    assert_eq!(out.error, None);
    assert_eq!(
        out.result,
        json!([
            true,
            409,
            "Conflict",
            false,
            "https://example.invalid/next",
            true,
            "test",
            [0, 255],
            [0, 255],
            true,
            "TypeError"
        ])
    );
}

#[test]
fn server_module_uses_shared_fetch() {
    let wrapper = include_str!("../../core/src/runtime/pod_http.js");
    let req = json!({"live": true,"pod_db":"","args":{"http":{"method":"POST","path":"/in"}},
      "code":format!("const DB = null, kv = null, UNUM = null;\n{wrapper}"),
      "modules":{"server.js":r#"
        export default {async fetch(request,{vault}) {
          const body = vault.form({a:'1',b:vault.ref('demo','token')});
          const response = await fetch(new Request('https://example.invalid',{method:'POST',body}));
          return Response.json([request.url,await response.text(),response.headers.get('x-test')]);
        }}
      "#}});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |frame| {
        let Frame::Fetch(f) = frame else { panic!("unexpected call") };
        assert_eq!(f.secret_body.unwrap(), json!({"form":{"a":"1","b":{"ref":"demo","field":"token"}}}));
        assert_eq!(f.redirect, "manual");
        Some(json!({"status":200,"binary":true,"body":"4pyT","headers":{"X-Test":"yes"}}).to_string())
    });
    assert_eq!(out.error, None);
    assert_eq!(out.result["body"], "[\"https://pod.invalid/in\",\"\u{2713}\",\"yes\"]");
}

#[test]
fn aborted_and_forged_requests_never_reach_host() {
    let req = json!({"live":true,"code":r#"
      const url = 'https://example.invalid';
      const c = new AbortController(); c.abort();
      const reply = JSON.parse(hostCall(JSON.stringify({fetch:{url,credentials:{a:'00000000-0000-0000-0000-000000000001'}}})));
      return [!!reply.error,await fetch(url,{signal:c.signal}).catch(e=>e.name),
        await fetch(url,{signal:AbortSignal.timeout(0)}).catch(e=>e.name),
        [...await new Response('\u2713').bytes()]];
    "#});
    let out = unum_runtime::run(serde_json::from_value(req).unwrap(), |_| panic!("unexpected call"));
    assert_eq!(out.error, None);
    assert_eq!(out.result, json!([true, "AbortError", "TimeoutError", [226, 156, 147]]));
}

#[test]
fn legacy_credentials_are_not_wire_options() {
    use unum_proto::runtime::{Fetch, Grant};
    let url = "https://example.invalid";
    for credential in [json!(null), json!("00000000-0000-0000-0000-000000000001")] {
        let legacy = json!({"url":url,"credential":credential});
        assert!(serde_json::from_value::<Fetch>(legacy.clone()).is_err());
        assert!(serde_json::from_value::<Grant>(legacy).is_err());
    }
    let legacy = json!({"capsule_fetch":{"alias":"mail","request":{"url":url}}});
    assert!(serde_json::from_value::<Frame>(legacy).is_err());
}

#[test]
fn legacy_credentials_never_downgrade_to_plain_fetch() {
    let mut req = json!({"live":true,"code":r#"
        const url = 'https://example.invalid';
        const source = new Request(url);
        for (const credential of ['mail','00000000-0000-0000-0000-000000000001',null,undefined]) {
          for (const run of [() => new Request(url,{credential}),
                             () => fetch(url,{credential}),
                             () => fetch(source,{credential})]) {
            try { await run(); } catch (e) {
              if (e instanceof TypeError && e.message.includes('credential')) continue;
              throw e;
            }
            throw Error('Accepted legacy option');
          }
        }
        return !!JSON.parse(hostCall(JSON.stringify({fetch:{url,credential:null}}))).error;
    "#});
    for capsule in [false, true] {
        if capsule {
            req["pod_db"] = json!("");
        }
        let out =
            unum_runtime::run(serde_json::from_value(req.clone()).unwrap(), |_| panic!("unexpected call"));
        assert_eq!(out.error, None);
        assert_eq!(out.result, json!(true));
    }
}
