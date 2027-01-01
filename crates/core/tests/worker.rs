use serde_json::{Value, json};
use std::{process::Stdio, time::Duration};
use tokio::{
    io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader},
    process::Command,
    time::timeout,
};
use unum_proto::runtime::{
    FILE_READ_BYTES, Frame, Output, ResourcePolicy, WorkerMessage,
    pipe::{CHUNK, HEADER, header},
};

enum Reply {
    Json(Value),
    Bytes(Vec<u8>),
    Malformed(Vec<u8>),
}

fn line(value: Value) -> Vec<u8> {
    let mut bytes = serde_json::to_vec(&value).unwrap();
    bytes.push(b'\n');
    bytes
}

async fn invoke(input: Vec<u8>, mut host: impl FnMut(u64, &Frame) -> Reply) -> Option<Output> {
    timeout(Duration::from_secs(15), async {
        let mut child = Command::new(env!("CARGO_BIN_EXE_unum-server"))
            .arg("runtime")
            .env_clear()
            .kill_on_drop(true)
            .stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .spawn()
            .unwrap();
        let mut stdin = child.stdin.take().unwrap();
        let mut stdout = BufReader::new(child.stdout.take().unwrap());
        stdin.write_all(&input).await.unwrap();
        // Read each Call before feeding its reply; never prefill a pipe with file data.
        let mut request = 0;
        let done = loop {
            let mut message = Vec::new();
            if stdout.read_until(b'\n', &mut message).await.unwrap() == 0 {
                break None;
            }
            assert_eq!(message.last(), Some(&b'\n'));
            let frame = match serde_json::from_slice(&message).unwrap() {
                WorkerMessage::Done(out) => break Some(*out),
                WorkerMessage::Call(frame) => frame,
            };
            request += 1;
            match host(request, &frame) {
                Reply::Json(value) => stdin.write_all(&line(value)).await.unwrap(),
                Reply::Bytes(data) => {
                    let stream = match frame {
                        Frame::Body { id, cancel: false } => {
                            assert!(!data.is_empty() && data.len() <= CHUNK);
                            id
                        }
                        Frame::Read { length, .. } => {
                            assert!(data.len() as u64 <= length && length <= FILE_READ_BYTES as u64);
                            0
                        }
                        _ => panic!("unexpected binary reply for {frame:?}"),
                    };
                    if data.is_empty() {
                        stdin.write_all(&header(request, stream, 0, 0, true).unwrap()).await.unwrap();
                    }
                    let mut chunks = data.chunks(CHUNK).enumerate().peekable();
                    while let Some((part, bytes)) = chunks.next() {
                        let prefix =
                            header(request, stream, part as u32, bytes.len(), chunks.peek().is_none())
                                .unwrap();
                        stdin.write_all(&prefix).await.unwrap();
                        stdin.write_all(bytes).await.unwrap();
                    }
                }
                Reply::Malformed(bytes) => {
                    stdin.write_all(&bytes).await.unwrap();
                    break None;
                }
            }
        };
        // EOF must unblock a truncated read. Drain before waiting, rejecting any late Done.
        drop(stdin);
        let mut trailing = Vec::new();
        stdout.read_to_end(&mut trailing).await.unwrap();
        let status = child.wait().await.unwrap();
        assert!(trailing.is_empty(), "unexpected worker output: {trailing:?}");
        assert_eq!(status.success(), done.is_some(), "worker exited with {status}");
        done
    })
    .await
    .expect("worker stdio timed out")
}

#[tokio::test]
async fn bad_input_and_interrupt_do_not_affect_the_next_worker() {
    assert!(invoke(b"not json\n".to_vec(), |_, frame| panic!("{frame:?}")).await.is_none());
    async fn run(code: &str) -> Output {
        let policy = ResourcePolicy { active_seconds: 1, ..Default::default() };
        invoke(line(json!({"code":code,"policy":policy})), |_, frame| panic!("{frame:?}")).await.unwrap()
    }
    let fault = run("while(true){}").await.fault.unwrap();
    assert_eq!(fault.code, "RUNTIME_TIMEOUT");
    assert_eq!(fault.limit, Some(1000));
    assert_eq!(fault.unit.as_deref(), Some("ms"));
    assert_eq!(run("return 42").await.result, 42);
}

#[tokio::test]
async fn file_read_assembles_binary_parts() {
    let size = CHUNK * 2 + 3;
    let code = r#"
        const bytes = await files.read('input', 7, args.size);
        for (let i = 0; i < bytes.length; i++) {
            if (bytes[i] !== (i & 255)) throw Error('wrong byte at ' + i);
        }
        const eof = await files.read('input', 7 + bytes.length, 1);
        return [bytes.length, eof.length];
    "#;
    let input = line(json!({"live":true,"code":code,"args":{"size":size}}));
    let out = invoke(input, |request, frame| {
        let Frame::Read { name, offset, length } = frame else { panic!("{frame:?}") };
        if request == 2 {
            assert_eq!((*offset, *length), (7 + size as u64, 1));
            return Reply::Bytes(Vec::new());
        }
        assert_eq!((request, name.as_str(), *offset, *length), (1, "input", 7, size as u64));
        Reply::Bytes((0..size).map(|i| i as u8).collect())
    })
    .await
    .unwrap();
    assert_eq!(out.error, None);
    assert_eq!(out.result, json!([size, 0]));
}

#[tokio::test]
async fn stream_pulls_use_binary_but_eof_and_cancel_use_json() {
    let code = r#"
        const open = async () => (await fetch('https://example.org/', {stream:true})).body.getReader();
        const first = await open();
        const a = await first.read();
        const eof = await first.read();
        const second = await open();
        const b = await second.read();
        await second.cancel();
        return [[...a.value], eof.done, [...b.value], (await second.read()).done];
    "#;
    let mut calls = 0;
    let out = invoke(line(json!({"live":true,"code":code})), |request, frame| {
        calls = request;
        match (request, frame) {
            (1 | 4, Frame::Fetch(fetch)) if fetch.stream => {
                Reply::Json(json!({"status":200,"headers":{},"stream":40+request}))
            }
            (2, Frame::Body { id: 41, cancel: false }) => Reply::Bytes(vec![0, 10, 255]),
            (5, Frame::Body { id: 44, cancel: false }) => Reply::Bytes(vec![128, 13, 0]),
            (3, Frame::Body { id: 41, cancel: false }) | (6, Frame::Body { id: 44, cancel: true }) => {
                Reply::Json(json!({"done":true,"chunk":""}))
            }
            _ => panic!("unexpected call {request}: {frame:?}"),
        }
    })
    .await
    .unwrap();
    assert_eq!(out.error, None);
    assert_eq!(calls, 6);
    assert_eq!(out.result, json!([[0, 10, 255], true, [128, 13, 0], true]));
}

#[tokio::test]
async fn invalid_binary_replies_exit_without_done() {
    let packet = |request, part, len| {
        let mut wire = header(request, 0, part, len, true).unwrap().to_vec();
        wire.resize(HEADER + len, 0xff);
        wire
    };
    let valid = packet(1, 0, 3);
    for wire in [
        packet(2, 0, 3), // wrong request
        packet(1, 1, 3), // skipped part zero
        packet(1, 0, 4), // exceeds requested length
        valid[..HEADER - 1].to_vec(),
        valid[..HEADER + 2].to_vec(),
    ] {
        let input =
            line(json!({"live":true,"code":"try { await files.read('input', 0, 3) } catch {} return 42"}));
        let mut replied = false;
        let done = invoke(input, |request, frame| {
            assert_eq!(request, 1);
            assert!(matches!(frame, Frame::Read { length: 3, .. }));
            replied = true;
            Reply::Malformed(wire.clone())
        })
        .await;
        assert!(replied && done.is_none(), "accepted {wire:?}");
    }
}
