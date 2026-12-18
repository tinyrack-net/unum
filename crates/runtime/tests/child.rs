#![cfg(target_os = "linux")]
use serde_json::json;
use std::{
    io::Write,
    process::{Command, Output, Stdio},
};
fn run(code: &str) -> Output {
    run_tests(code, "")
}
fn run_tests(code: &str, tests: &str) -> Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_agent-runtime"))
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    let req = json!({"code":code,"tests":tests,"inputs":{"a":"ok"},"responses":{"https://example.org/":{"status":200,"body":"42"}}});
    child.stdin.take().unwrap().write_all(req.to_string().as_bytes()).unwrap();
    child.wait_with_output().unwrap()
}
#[test]
fn isolated_ts() {
    let o = run(
        r#"const x:number=await (await fetch('https://example.org/')).json();await files.writeText('b',await files.readText('a'));await storage.set('x',x);return [typeof process,typeof require,typeof Deno,x]"#,
    );
    assert!(o.status.success(), "{:?}", o);
    let v: serde_json::Value = serde_json::from_slice(&o.stdout).unwrap();
    assert_eq!(v["result"], json!(["undefined", "undefined", "undefined", 42]));
    assert_eq!(v["files"]["b"], "ok");
    assert_eq!(v["storage"]["x"], 42);
}
#[test]
fn denies_ambient_access() {
    for code in ["await files.readText('private')", "await fetch('https://not-approved.example/')"] {
        let out = run(code);
        let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
        assert!(v["error"].as_str().unwrap().contains("Missing"));
    }
    let out = run("while(true){}");
    assert!(!out.status.success() || String::from_utf8_lossy(&out.stdout).contains("interrupted"));
}
#[test]
fn test_report() {
    let out = run_tests(
        "console.debug({x:4});await files.writeText('out','preview');return 4;",
        "test('bad',()=>assert(false,'wrong'));test('good',async()=>assert(await files.readText('out')==='preview'&&result===4));",
    );
    let v: serde_json::Value = serde_json::from_slice(&out.stdout).unwrap();
    assert!(v["tests"][0]["error"].as_str().unwrap().contains("wrong"));
    assert_eq!(v["tests"][1]["name"], "good");
    assert!(v["tests"][1]["error"].is_null());
    assert_eq!(v["trace"], json!(["write out", "read out"]));
}
