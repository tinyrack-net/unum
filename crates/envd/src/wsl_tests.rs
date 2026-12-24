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
    let OpValue::Dir { entries } = guest.files(Op::ListDir { path: root.clone(), page: None }).await? else {
        panic!()
    };
    assert_eq!(entries.len(), 1);
    let page = unum_proto::envd::FolderWindow { offset: 0, limit: 1, hidden: false };
    let OpValue::Folders(folders) = guest.files(Op::ListDir { path: root.clone(), page: Some(page) }).await?
    else {
        panic!()
    };
    assert_eq!(folders.total, 1);
    assert_eq!(folders.names[0], entries[0].name);
    assert!(entries[0].is_dir);
    assert_eq!(format!("{root}/{}", entries[0].name), dir);
    let searches = Searches::default();
    let OpValue::Search(page) = searches.page(&guest, root.clone(), "테스트".into(), false, None).await?
    else {
        panic!()
    };
    assert_eq!(page.paths, std::slice::from_ref(&dir));
    guest
        .run(
            r#"cd -- "$1"; i=0; while [ "$i" -lt 35 ]; do mkdir "item-$i"; i=$((i+1)); done"#,
            &root,
            None,
            0,
        )
        .await?;
    let OpValue::Search(first) = searches.page(&guest, root.clone(), "item".into(), false, None).await?
    else {
        panic!()
    };
    assert_eq!(first.paths.len(), 32);
    assert!(first.cursor.is_some());
    let OpValue::Search(last) =
        searches.page(&guest, root.clone(), "item".into(), false, first.cursor).await?
    else {
        panic!()
    };
    assert_eq!(last.paths.len(), 3);
    assert!(last.cursor.is_none());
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
