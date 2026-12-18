use serde_json::json;
use std::{
    io::Write,
    process::{Command, Stdio},
};

fn invoke(input: &[u8]) -> std::process::Output {
    let mut child = Command::new(env!("CARGO_BIN_EXE_unum-server"))
        .arg("runtime")
        .env_clear()
        .stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .spawn()
        .unwrap();
    child.stdin.take().unwrap().write_all(input).unwrap();
    child.wait_with_output().unwrap()
}
#[test]
fn bad_input_and_interrupt_do_not_affect_the_next_worker() {
    assert!(!invoke(b"not json\n").status.success());
    let run = |code: &str| {
        let out = invoke(format!("{}\n", json!({"code":code})).as_bytes());
        assert!(out.status.success());
        serde_json::from_slice::<serde_json::Value>(&out.stdout).unwrap()["Done"].clone()
    };
    assert!(run("while(true){}")["error"].as_str().unwrap().contains("interrupted"));
    assert_eq!(run("return 42")["result"], 42);
}
