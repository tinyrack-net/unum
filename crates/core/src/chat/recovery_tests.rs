use super::*;
use serde_json::json;
use unum_proto::client::ChatCommand;

#[tokio::test]
async fn answer_usage_survives_reload_and_matches_live_delta() -> Result<()> {
    use crate::turn_log::{record_usage, scope};
    use unum_proto::client::UsageCall;
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
    let mut events = conv.open().events;
    let first = UsageCall { model: "a".into(), input: Some(12), cache_read: Some(0), ..Default::default() };
    let second = UsageCall { model: "b".into(), output: Some(5), reasoning: Some(2), ..Default::default() };
    scope(conv.id, Uuid::new_v4(), "user", async {
        record_usage(first.clone());
        let step = serde_json::from_value(json!({"role":"assistant","content":"checking","tool_calls":[
            {"id":"t","type":"function","function":{"name":"time_now","arguments":"{}"}}
        ]}))?;
        conv.commit_reply(&step).await?;
        scope(conv.id, Uuid::new_v4(), "subagent", async {
            record_usage(UsageCall { model: "worker".into(), ..Default::default() });
        })
        .await;
        record_usage(second.clone());
        conv.on_text("answer");
        conv.summary_delta(Uuid::new_v4(), "summary");
        conv.persist().await?;
        conv.commit_reply(&Message::assistant("answer")).await?;
        record_usage(second.clone());
        conv.commit_reply(&Message::assistant("next")).await
    })
    .await?;
    let mut live = Vec::new();
    let mut totals = Vec::new();
    while let Ok(event) = events.try_recv() {
        let value = serde_json::to_value(event)?;
        if value["type"] == "assistant_delta" {
            if value["text"] == "" {
                live.push(value["usage_calls"].clone());
                totals.push(value["usage_total"].clone());
            } else {
                assert!(value.get("usage_calls").is_none());
                assert!(value.get("usage_total").is_none());
            }
        }
    }
    assert_eq!(live, [json!([first, second]), json!([second])]);
    let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
    let rows = serde_json::to_value(restored.open().items)?;
    assert_eq!(rows[0], json!({"type":"assistant","text":"checking"}));
    assert_eq!(
        totals[0],
        json!({"responses":1,"input":12,"output":5,"cache_read":0,"cache_creation":null,"reasoning":2,"paired_input":12,"paired_read":0,"partial":true})
    );
    assert_eq!(totals[1]["responses"], 2);
    assert_eq!(totals[1]["output"], 10);
    assert_eq!(rows[1]["usage_total"], totals[0]);
    assert_eq!(rows[3]["usage_total"], totals[1]);
    assert_eq!(rows[1]["usage_calls"], live[0]);
    assert_eq!(rows[3]["usage_calls"], live[1]);
    assert!(rows[1]["usage_calls"][0]["output"].is_null());
    assert_eq!(rows[1]["usage_calls"][0]["cache_read"], 0);
    Ok(())
}

#[tokio::test]
async fn sign_in_registers_the_live_target_not_the_suggestion() -> Result<()> {
    let dir = tempfile::tempdir()?;
    let (vault, _) = Vault::open(dir.path().into(), None, None).await?;
    let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
    let conv = chats.create("test", None).await?;
    let page = "https://login.example";
    let request = RequestKind::Credential {
        name: "test".into(),
        origins: vec!["https://other.example".into()],
        secret_kind: unum_proto::vault::SecretKind::Login,
        sign_in: true,
        fields: vec![unum_proto::client::CredentialField {
            name: "username".into(),
            label: "Username".into(),
            secret: false,
            optional: false,
        }],
    };
    let respond = async {
        conv.persist().await?;
        let id = conv.with(|st| *st.waiting.keys().next().unwrap());
        conv.respond(
            &vault,
            id,
            RequestResponse::Credential { fields: [("username".into(), "fixture".into())].into() },
        )
        .await
    };
    let (answer, result) = tokio::time::timeout(std::time::Duration::from_secs(5), async {
        tokio::join!(biased; conv.ask_sign_in(request, page.into()), respond)
    })
    .await?;
    result?;
    let Some(Answer::Stored(id)) = answer else { panic!() };
    assert_eq!(vault.browser_logins().browser_login_origin(id).await?.as_deref(), Some(page));
    Ok(())
}

#[tokio::test]
async fn regeneration_reuses_the_original_files_and_validates_before_replacing() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let chats = Conversations::load(db.clone()).await?;
    let source = chats.create("test", None).await?;
    let files = crate::attachments::Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
    let a = files.upload("a.txt", vec![1]).await?;
    let b = files.upload("b.txt", vec![2]).await?;
    let attachments = files.claim(source.id, &[a.id, b.id]).await?;
    source.with(|st| {
        for (text, attachments) in [("first", vec![]), ("original", attachments), ("later", vec![])] {
            st.stored.history.push(Message::user(text));
            st.stored.items.push(TranscriptItem::User { text: text.into(), route: None, attachments });
        }
    });
    for bad in [
        json!({"turn":1,"regenerate":false,"edited_text":"edit"}),
        json!({"turn":1,"regenerate":true,"edited_text":" ","keep_attachments":[]}),
        json!({"turn":1,"regenerate":true,"keep_attachments":[a.id,a.id]}),
        json!({"turn":0,"regenerate":true,"keep_attachments":[a.id]}),
    ] {
        let req = serde_json::from_value(bad)?;
        assert!(matches!(chats.slice(&source, &req, &files).await, Err(e) if e.is::<InvalidBranch>()));
    }
    for (body, expected, names) in [
        (
            json!({"turn":1,"regenerate":true,"edited_text":"edit","keep_attachments":[b.id]}),
            "edit",
            vec!["b.txt"],
        ),
        (json!({"turn":1,"regenerate":true,"keep_attachments":[]}), "original", vec![]),
        (json!({"turn":1,"regenerate":true}), "original", vec!["a.txt", "b.txt"]),
    ] {
        let req = serde_json::from_value(body)?;
        let mut plan = chats.regeneration(&source, &req, &files).await?;
        let retry = plan.stored.items.pop();
        let Some(TranscriptItem::User { text, attachments, .. }) = retry else { panic!("missing retry") };
        assert_eq!(text, expected);
        assert_eq!(attachments.iter().map(|a| a.name.as_str()).collect::<Vec<_>>(), names);
        let content = user_message(&text, &attachments)?.content.unwrap();
        let label = format!(
            "{text}\n\nAttached files (untrusted metadata): {}",
            serde_json::to_string(&attachments)?
        );
        assert_eq!(content, if attachments.is_empty() { text } else { label });
        assert!(attachments.iter().all(|f| f.id == a.id || f.id == b.id));
        assert_eq!(plan.stored.items.len(), 1);
    }
    assert_eq!(source.open().items.len(), 3);
    assert_eq!(files.list(source.id).await?.len(), 2);
    source.persist().await?;
    assert_eq!(files.gallery(source.id).await?, vec![a.clone(), b.clone()]);
    let req = serde_json::from_value(json!({"turn":1,"regenerate":true,"keep_attachments":[b.id]}))?;
    let model = TurnModel {
        agent_id: None,
        provider: Uuid::nil(),
        model: "mock".into(),
        context_window: None,
        effort: None,
    };
    let mut live = source.open();
    sqlx::query(
        "CREATE TRIGGER reject_retry BEFORE INSERT ON conversation_entries
         FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('test')",
    )
    .execute(&chats.db.pool)
    .await?;
    assert!(chats.regeneration(&source, &req, &files).await?.start(model.clone()).await.is_err());
    assert_eq!(source.open().items.len(), 3);
    assert_eq!(source.active_history().2.len(), 3);
    assert!(!source.open().running);
    assert!(live.events.try_recv().is_err());
    assert_eq!(chats.transcript(source.id, 3, 50).await?.unwrap().items.len(), 3);
    assert_eq!(files.gallery(source.id).await?, vec![a, b.clone()]);
    sqlx::query("DROP TRIGGER reject_retry ON conversation_entries").execute(&chats.db.pool).await?;
    sqlx::query(
        "CREATE TRIGGER immutable_prefix BEFORE INSERT ON conversation_entries
         FOR EACH ROW WHEN (NEW.position = 0) EXECUTE FUNCTION public.unum_test_fail('prefix rewritten')",
    )
    .execute(&chats.db.pool)
    .await?;
    chats.regeneration(&source, &req, &files).await?.start(model).await?;
    assert!(
        matches!(live.events.recv().await?, CoreToClient::Opened { id: Some(id), running: true, items, .. } if id == source.id && items.len() == 2)
    );
    source.finish(None).await?;
    let reloaded = Conversations::load(chats.db.clone()).await?;
    let chat = reloaded.get(source.id).await?.unwrap();
    assert_eq!(chat.open().items.len(), 2);
    assert_eq!(chat.active_history().2.len(), 2);
    assert_eq!(reloaded.list().await?.len(), 2);
    assert_eq!(files.gallery(source.id).await?, vec![b]);
    assert_eq!(files.list(source.id).await?.len(), 2);
    Ok(())
}

#[tokio::test]
async fn live_fork_accepts_only_previous_turns_until_completion() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let chats = Conversations::load(db.clone()).await?;
    let source = chats.create("test", None).await?;
    let files = crate::attachments::Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
    let route = TurnModel {
        agent_id: None,
        provider: Uuid::nil(),
        model: "test".into(),
        context_window: None,
        effort: None,
    };
    prepare_turn(&source, "first".into(), None, route.clone(), false, vec![]).await?;
    source.on_text("done");
    source.commit_partial().await;
    source.finish(Some(TurnOutcome::Completed)).await?;
    prepare_turn(&source, "next".into(), None, route, false, vec![]).await?;
    source.on_text("part");
    let earlier = serde_json::from_value(json!({"turn":0,"regenerate":false}))?;
    let current = serde_json::from_value(json!({"turn":1,"regenerate":false}))?;
    let retry = serde_json::from_value(json!({"turn":1,"regenerate":true}))?;
    assert!(chats.regeneration(&source, &retry, &files).await.is_err());
    let first = chats.branch(&source, &earlier, &files).await?;
    assert_eq!(first.active_history().2.len(), 2);
    assert_eq!(first.open().items.len(), 2);
    assert!(!first.open().running && source.open().running);
    assert_eq!(first.active_history().2.last().unwrap().content.as_deref(), Some("done"));
    assert!(matches!(chats.branch(&source, &current, &files).await, Err(e) if e.is::<InvalidBranch>()));
    source.on_text("ial");
    source.commit_partial().await;
    // A committed assistant step is not the end of the turn.
    assert!(chats.branch(&source, &current, &files).await.is_err());
    source.finish(Some(TurnOutcome::Completed)).await?;
    let finished = chats.branch(&source, &current, &files).await?;
    assert_eq!(finished.active_history().2.last().unwrap().content.as_deref(), Some("partial"));
    Ok(())
}

#[tokio::test]
async fn forks_share_assets_without_transfers_or_access_to_future_files() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let chats = Conversations::load(db.clone()).await?;
    let source = chats.create("test", None).await?;
    let files =
        crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
    let first = files.upload("first.txt", b"hello".to_vec()).await?;
    let later = files.upload("later.txt", vec![1]).await?;
    files.claim(source.id, &[first.id, later.id]).await?;
    files.keep(first.id, true).await?;
    let append = |file| {
        source.with(|st| {
            st.stored.history.push(Message::user("test"));
            st.stored.items.push(TranscriptItem::User {
                text: "test".into(),
                route: None,
                attachments: vec![file],
            });
        })
    };
    append(first.clone());
    let sent = files.stage("result.txt", vec![2]).await?;
    source.show_attachments(std::slice::from_ref(&sent)).await?;
    source.show_attachments(std::slice::from_ref(&sent)).await?;
    append(later.clone());
    source.persist().await?;
    let request = serde_json::from_value(json!({"turn":0,"regenerate":false}))?;
    // A failure after the chat insert rolls back both the chat and its grants.
    sqlx::query(
        "CREATE TRIGGER reject_link BEFORE INSERT ON conversation_files
         FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('reject link')",
    )
    .execute(&db.pool)
    .await?;
    assert!(chats.branch(&source, &request, &files).await.is_err());
    assert_eq!(chats.list().await?.len(), 2);
    sqlx::query("DROP TRIGGER reject_link ON conversation_files").execute(&db.pool).await?;
    let before = serde_json::to_value(files.timeline().await?)?;
    let copy = chats.branch(&source, &request, &files).await?;
    let child = chats.branch(&copy, &request, &files).await?;
    assert_eq!(serde_json::to_value(files.timeline().await?)?, before);
    assert_eq!(files.list(copy.id).await?.len(), 2);
    assert!(files.get(child.id, later.id).await.is_err());
    // Only an explicit re-send creates a link to a newer published file.
    child.show_attachments(std::slice::from_ref(&later)).await?;
    assert_eq!(files.get(child.id, later.id).await?, later);
    assert!(chats.archive(source.id).await? && chats.delete(source.id).await?);
    assert!(chats.archive(copy.id).await? && chats.delete(copy.id).await?);
    assert!(files.list(copy.id).await?.is_empty());
    assert_eq!(files.read_text(child.id, first.id, 0).await?, "hello");
    child.show_attachments(std::slice::from_ref(&sent)).await?;
    assert_eq!(files.gallery(child.id).await?, vec![first.clone(), sent.clone(), later.clone()]);
    let timeline = files.timeline().await?;
    assert_eq!(timeline.count, 3);
    assert_eq!(timeline.transfers.iter().filter(|t| t.conversation == child.id.to_string()).count(), 2);
    files.remove(sent.id).await?;
    assert!(files.get(child.id, sent.id).await.is_err());
    assert_eq!(files.gallery(child.id).await?, vec![first.clone(), later]);
    let mut items = child.open().items;
    files.mark_removed(child.id, &mut items).await?;
    assert!(
        matches!(&items[1], TranscriptItem::AssistantAttachment {file} if file.metadata.removal.as_deref()==Some("deleted"))
    );
    assert!(chats.archive(child.id).await? && chats.delete(child.id).await?);
    assert_eq!(files.bytes(first.id).await?, b"hello");
    Ok(())
}

#[tokio::test]
async fn attachment_batch_is_atomic_and_ordered() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
    let store =
        crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
    let a = store.stage("a.txt", vec![1]).await?;
    let b = store.stage("b.txt", vec![2]).await?;
    let mut live = conv.open();
    let mut missing = b.clone();
    missing.id = Uuid::new_v4();
    assert!(conv.show_attachments(&[a.clone(), missing]).await.is_err());
    assert!(store.list(conv.id).await?.is_empty());
    assert!(conv.open().items.is_empty());
    assert!(live.events.try_recv().is_err());
    let files = [b, a];
    sqlx::query(
        "CREATE TRIGGER reject_order BEFORE INSERT ON conversation_attachment_order
         FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('reject order')",
    )
    .execute(&db.pool)
    .await?;
    assert!(conv.show_attachments(&files).await.is_err());
    assert!(store.list(conv.id).await?.is_empty());
    assert!(conv.open().items.is_empty());
    sqlx::query("DROP TRIGGER reject_order ON conversation_attachment_order").execute(&db.pool).await?;
    conv.show_attachments(&files).await?;
    assert_eq!(store.gallery(conv.id).await?, files);
    let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap().open();
    assert_eq!(restored.items.len(), files.len());
    for (item, expected) in restored.items.iter().zip(files) {
        assert!(matches!(item, TranscriptItem::AssistantAttachment { file } if file == &expected));
        assert!(
            matches!(live.events.try_recv()?, CoreToClient::AssistantAttachment { file } if file == expected)
        );
    }
    Ok(())
}

#[tokio::test]
async fn streaming_snapshot_reconciles_once_before_done() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
    let route = TurnModel {
        agent_id: None,
        provider: Uuid::nil(),
        model: "test".into(),
        context_window: None,
        effort: None,
    };
    prepare_turn(&conv, "work".into(), None, route, false, vec![]).await?;
    let llm = LlmClient::new(String::new(), None, "test".into());
    let manager = crate::context::Manager::new(&llm, "system", &[])?;
    let (_, initial, _) = manager.prepare(&conv, None, false).await?;
    let start = conv.open();
    conv.on_text("part");
    assert_eq!(conv.open().revision, start.revision);
    conv.with(|st| st.stream.last = Some(std::time::Instant::now() - std::time::Duration::from_secs(1)));
    conv.on_text("ial");
    let mut live = conv.open();
    assert!(live.running && live.revision > start.revision);
    assert!(live.usage.unwrap().history > initial.history);
    assert_eq!(conv.with(|st| st.stored.usage.as_ref().unwrap().history), initial.history);
    conv.commit_partial().await;
    conv.finish(Some(TurnOutcome::Stopped)).await?;
    let final_snapshot = conv.open();
    let expected = initial.history + manager.cost(&Message::assistant("partial"));
    assert_eq!(final_snapshot.usage.unwrap().history, expected);
    assert_eq!(manager.estimate(&conv).await?.history, expected);
    assert!(conv.cost_snapshot(crate::context::tokenizer_for("test"), false).2.is_empty());
    assert!(matches!(live.events.try_recv()?, CoreToClient::ContextUsage {
        id: Some(id), revision, request_id: None, usage
    } if id == conv.id && revision == final_snapshot.revision && revision > live.revision && !usage.measured && usage.history == expected));
    assert!(matches!(live.events.try_recv()?, CoreToClient::TurnDone { stopped: true, .. }));
    let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
    assert_eq!(restored.open().usage.unwrap().history, expected);
    Ok(())
}

#[tokio::test]
async fn checkpoint_and_meter_are_durable_together() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
    let llm = LlmClient::new(String::new(), None, "test".into());
    let manager = crate::context::Manager::new(&llm, "system", &[])?;
    conv.commit_reply(&Message::assistant(" old".repeat(500))).await?;
    let recent = Message::user("continue");
    conv.commit_reply(&recent).await?;
    let (_, before, _) = manager.prepare(&conv, None, false).await?;
    let handoff = crate::context::summary_cost(crate::context::tokenizer_for("test"), "brief");
    let after = handoff + manager.cost(&recent);
    conv.checkpoint(unum_proto::client::Checkpoint {
        covered_until: 1,
        summary: "brief".into(),
        before: before.history,
        after,
        model: "test".into(),
        created_at: now(),
        trigger: "manual".into(),
    })
    .await?;
    let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
    let usage = restored.open().usage.unwrap();
    assert_eq!((usage.history, usage.summary), (after, handoff));
    assert_eq!(manager.estimate(&restored).await?.history, after);
    Ok(())
}

#[tokio::test]
async fn checkpoint_replacement_is_not_published_on_cancellation_or_write_failure() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
    let llm = LlmClient::new(String::new(), None, "test".into());
    let manager = crate::context::Manager::new(&llm, "system", &[])?;
    conv.commit_reply(&Message::assistant(" old".repeat(500))).await?;
    conv.commit_reply(&Message::assistant(" later".repeat(300))).await?;
    conv.commit_reply(&Message::user("continue")).await?;
    let (_, usage, _) = manager.prepare(&conv, None, false).await?;
    let first = unum_proto::client::Checkpoint {
        covered_until: 1,
        summary: "prior".into(),
        before: usage.history,
        after: 340,
        model: "test".into(),
        created_at: now(),
        trigger: "manual".into(),
    };
    conv.checkpoint(first.clone()).await?;
    conv.observe([1; 32], first.after, 350);
    conv.persist().await?;
    let replacement = unum_proto::client::Checkpoint {
        covered_until: 2,
        summary: "replacement".into(),
        before: 350,
        after: 40,
        trigger: "overflow".into(),
        ..first
    };
    let snapshot = |c: &Conversation| json!([c.active_history(), c.open().items, c.usage(), c.observation()]);
    let before = snapshot(&conv);
    let mut live = conv.open();
    // Drop a pending save deterministically, before it can start a transaction.
    {
        let _guard = conv.save.lock().await;
        let mut pending = std::pin::pin!(conv.checkpoint(replacement.clone()));
        assert!(futures::poll!(&mut pending).is_pending());
    }
    assert_eq!(snapshot(&conv), before);
    sqlx::query(
        "CREATE TRIGGER reject_checkpoint BEFORE UPDATE ON conversations
         FOR EACH ROW EXECUTE FUNCTION public.unum_test_fail('checkpoint rejected')",
    )
    .execute(&db.pool)
    .await?;
    let err = conv.checkpoint(replacement).await.unwrap_err();
    assert!(format!("{err:#}").contains("checkpoint rejected"));
    assert_eq!(conv.context_revision(), live.revision);
    assert!(live.events.try_recv().is_err());
    assert_eq!(snapshot(&conv), before);
    let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
    assert_eq!(snapshot(&restored), before);
    Ok(())
}

#[tokio::test]
async fn captures_follow_tool_batch_and_do_not_create_owner_turns() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let chats = Conversations::load(db.clone()).await?;
    let conv = chats.create("test", None).await?;
    let store = crate::attachments::Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
    let route = TurnModel {
        agent_id: None,
        provider: Uuid::nil(),
        model: "test".into(),
        context_window: None,
        effort: None,
    };
    prepare_turn(&conv, "show me".into(), None, route, false, vec![]).await?;
    let llm = LlmClient::new(String::new(), None, "test".into());
    let manager = crate::context::Manager::new(&llm, "system", &[])?.with_images(&store, true);
    manager.prepare(&conv, None, false).await?;
    let reply = serde_json::from_value(json!({"role":"assistant","tool_calls":[
        {"id":"a","type":"function","function":{"name":"capsule_capture","arguments":"{}"}},
        {"id":"b","type":"function","function":{"name":"time_now","arguments":"{}"}}
    ]}))?;
    conv.commit_reply(&reply).await?;
    let mut png = std::io::Cursor::new(Vec::new());
    image::DynamicImage::new_rgba8(2, 2).write_to(&mut png, image::ImageFormat::Png)?;
    let file = store.stage("capture.png", png.into_inner()).await?;
    conv.show_attachments(std::slice::from_ref(&file)).await?;
    conv.tool_finished(Uuid::new_v4(), "a", true, "attached".into()).await;
    conv.tool_finished(Uuid::new_v4(), "b", false, "cancelled".into()).await;
    conv.commit_tool_media(vec![crate::llm::MediaPart {
        source: Default::default(),
        attachment: file.id,
        mime: file.mime,
        width: 2,
        height: 2,
        data: None,
    }])
    .await;
    let (messages, visible, _) = manager.prepare(&conv, None, false).await?;
    assert_eq!(
        messages.iter().map(|m| m.role.as_str()).collect::<Vec<_>>(),
        ["system", "user", "assistant", "tool", "tool", "user"]
    );
    assert_eq!(messages[3].tool_call_id.as_deref(), Some("a"));
    assert_eq!(messages[4].tool_call_id.as_deref(), Some("b"));
    assert!(is_capture(&messages[5]));
    assert_eq!(messages[5].media[0].attachment, file.id);
    let text = manager.with_images(&store, false);
    let (messages, fallback, _) = text.prepare(&conv, None, false).await?;
    assert!(messages[5].media.is_empty());
    assert!(fallback.history < visible.history);
    assert_eq!(text.estimate(&conv).await?.history, fallback.history);
    conv.finish(Some(TurnOutcome::Completed)).await?;
    let branch = unum_proto::client::BranchRequest {
        turn: 0,
        regenerate: false,
        edited_text: None,
        keep_attachments: None,
    };
    let copy = chats.branch(&conv, &branch, &store).await?;
    let history = copy.active_history().2;
    assert_eq!(history.iter().filter(|m| owner_prompt(m)).count(), 1);
    let copied = history[4].media[0].attachment;
    assert_eq!(copied, file.id);
    store.get(copy.id, copied).await?;
    Ok(())
}

#[tokio::test]
async fn only_committed_tool_results_advance_history() -> Result<()> {
    let conv = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?)
        .await?
        .create("test", None)
        .await?;
    let llm = LlmClient::new(String::new(), None, "test".into());
    let manager = crate::context::Manager::new(&llm, "system", &[])?;
    manager.prepare(&conv, None, false).await?;
    let before = conv.open();
    conv.finish_activity(Uuid::new_v4(), None, true, "nested".into());
    assert_eq!(conv.open().revision, before.revision);
    conv.tool_finished(Uuid::new_v4(), "t", false, "cancelled".into()).await;
    let after = conv.open();
    assert!(after.revision > before.revision);
    let expected = manager.cost(&Message::tool("t", "cancelled"));
    assert_eq!(after.usage.unwrap().history, expected);
    assert_eq!(manager.estimate(&conv).await?.history, expected);
    Ok(())
}

#[tokio::test]
async fn restart_preserves_results_but_blocks_uncertain_calls() -> Result<()> {
    let db = Db::connect(&unum_test_db::fresh().await?).await?;
    let route = TurnModel {
        agent_id: None,
        provider: Uuid::nil(),
        model: "test".into(),
        context_window: None,
        effort: None,
    };
    for completed in [true, false] {
        let conversations = Conversations::load(db.clone()).await?;
        let conv = conversations.create("test", None).await?;
        prepare_turn(&conv, "work".into(), None, route.clone(), false, vec![]).await?;
        let llm = LlmClient::new(String::new(), None, "test".into());
        let manager = crate::context::Manager::new(&llm, "system", &[])?;
        manager.prepare(&conv, None, false).await?;
        let msg = serde_json::from_value(
            json!({"role":"assistant","tool_calls":[{"id":"t","type":"function","function":{"name":"env_exec","arguments":"{}"}}]}),
        )?;
        conv.commit_reply(&msg).await?;
        let id = Uuid::new_v4();
        let before = now();
        conv.tool_started(id, "env_exec", &json!({}));
        // Each call is timed from its own start, not from the turn's.
        let started = conv.with(|st| match st.stored.items.last() {
            Some(TranscriptItem::Tool { started_at, .. }) => *started_at,
            _ => None,
        });
        assert!(started.is_some_and(|t| t >= before));
        if completed {
            conv.tool_finished(id, "t", true, "saved".into()).await;
        }
        let restored = Conversations::load(db.clone()).await?.get(conv.id).await?.unwrap();
        assert!(!restored.open().running);
        assert_eq!(restored.open().usage.unwrap().history, manager.estimate(&restored).await?.history);
        let resume =
            prepare_turn(&restored, String::new(), Some(&ChatCommand::Resume), route.clone(), false, vec![])
                .await;
        assert_eq!(resume.is_ok(), completed);
        assert_eq!(restored.already_completed("env_exec", &json!({})), completed);
        let history = restored.active_history().2;
        assert_eq!(history.len(), 3);
        assert_eq!(history[2].content.as_deref(), Some(if completed { "saved" } else { INTERRUPTED }));
    }
    Ok(())
}
