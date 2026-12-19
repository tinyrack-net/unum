use super::*;

#[tokio::test]
async fn guest_operations() -> Result<()> {
    // Run directly on Linux or opt in to an existing Windows test distribution.
    let id = if cfg!(windows) {
        let Ok(value) = std::env::var("UNUM_TEST_WSL_ID") else { return Ok(()) };
        value.parse()?
    } else {
        uuid::Uuid::nil()
    };
    let guest = Distribution(id);
    let OpValue::Home { path } = guest.files(Op::Home).await? else { panic!() };
    assert!(path.starts_with('/'));
    let root = format!("/tmp/unum-test-{}", uuid::Uuid::new_v4());
    let dir = format!("{root}/테스트 ' $(false)\nline");
    let path = format!("{dir}/binary");
    let data = STANDARD.encode([0, 128, 255, 13, 10]);
    guest.files(Op::WriteBytes { path: path.clone(), data: data.clone() }).await?;
    let OpValue::Bytes { data: actual } = guest.files(Op::ReadBytes { path: path.clone() }).await? else {
        panic!()
    };
    assert_eq!(actual, data);
    let OpValue::File { truncated, .. } =
        guest.files(Op::ReadFile { path: path.clone(), max_bytes: Some(1) }).await?
    else {
        panic!()
    };
    assert!(truncated);
    let OpValue::Dir { entries } = guest.files(Op::ListDir { path: root.clone() }).await? else { panic!() };
    assert_eq!(entries.len(), 1);
    assert!(entries[0].is_dir);
    assert_eq!(format!("{root}/{}", entries[0].name), dir);
    let OpValue::Search(page) = guest
        .files(Op::SearchDirs { root: root.clone(), query: "테스트".into(), hidden: false, cursor: None })
        .await?
    else {
        panic!()
    };
    assert_eq!(page.paths, std::slice::from_ref(&dir));
    assert!(guest.files(Op::CreateDir { path: dir.clone() }).await.is_err());
    let out = guest
        .shell(&ExecRequest {
            cmd: r#"printf '%s' "+$UNUM_VALUE""#.into(),
            cwd: Some(dir),
            env: vec![("UNUM_VALUE".into(), "hello world".into())],
            stdin: None,
            timeout_sec: None,
        })?
        .output()
        .await?;
    assert!(out.status.success(), "{}", String::from_utf8_lossy(&out.stderr));
    assert!(out.stdout.ends_with(b"+hello world"));
    guest.run(r#"rm -r -- "$1""#, &root, None, 0).await?;
    Ok(())
}
