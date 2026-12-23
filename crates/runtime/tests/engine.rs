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
    let out = run("while(true){}");
    let msg = out["error"].as_str().unwrap();
    assert!(
        msg.contains("interrupted: active_ms=") && msg.contains("limit_ms=30000 host_wait_ms=0"),
        "{msg}"
    );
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
    assert!(msg.contains("output bytes limit exceeded: actual=") && msg.contains("limit=4194304"), "{msg}");
    let out = run("return new ArrayBuffer(300*1024*1024)");
    let msg = out["error"].as_str().unwrap();
    assert!(msg.contains("allocated_after_error_bytes=") && msg.contains("limit_bytes=268435456"), "{msg}");
}
