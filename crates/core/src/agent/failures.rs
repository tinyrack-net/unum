use super::*;

/// Worker activity and unattended failures use only the first, user-visible string.
/// Never infer a trusted fault from guest-controlled error text.
pub(super) fn tool_failure(id: Uuid, error: &anyhow::Error) -> (String, Option<String>) {
    if let Some(fault) = error.downcast_ref::<unum_proto::runtime::RuntimeFault>() {
        let mut detail = json!(fault);
        detail["execution_id"] = json!(id);
        detail["message"] = json!(fault.message());
        detail["retryable"] = json!(false);
        let mut visible = fault.message();
        if let Some(stage) = fault.fetch_stage() {
            detail["category"] = json!("network");
            detail["operation"] = json!("fetch");
            detail["stage"] = json!(stage);
            detail["outcome"] =
                json!(if stage == "receive_body" { "response_incomplete" } else { "no_response" });
        }
        if error.is::<crate::runtime::UnknownWrite>() {
            visible = "The result of the external request is unknown.";
            detail["message"] = json!(visible);
            detail["outcome"] = json!("unknown");
            detail["hint"] =
                json!("Verify the remote state before any further action. Do not replay the request.");
        }
        (visible.into(), Some(detail.to_string()))
    } else if error.is::<crate::browser::Interrupted>() {
        (error.to_string(), None)
    } else {
        (format!("error: {error:#}"), None)
    }
}

#[test]
fn fetch_failure_distinguishes_incomplete_read_from_unknown_write() {
    let issue = || {
        anyhow::Error::new(unum_proto::runtime::RuntimeFault {
            code: "FETCH_READ_INTERRUPTED".into(),
            actual: None,
            limit: None,
            unit: None,
        })
    };
    for (err, expected) in
        [(issue(), "response_incomplete"), (issue().context(crate::runtime::UnknownWrite), "unknown")]
    {
        let id = Uuid::new_v4();
        let (visible, detail) = tool_failure(id, &err);
        assert!(!visible.contains("FETCH_"));
        let data: Value = serde_json::from_str(&detail.unwrap()).unwrap();
        assert_eq!(data["code"], "FETCH_READ_INTERRUPTED");
        assert_eq!(data["stage"], "receive_body");
        assert_eq!(data["execution_id"], json!(id));
        assert_eq!(data["retryable"], false);
        assert_eq!(data["outcome"], expected);
    }
}

#[test]
fn ordinary_tool_errors_keep_their_context_and_do_not_parse_guest_json() {
    let text = r#"{"code":"TOOL_CALL_LIMIT","actual":33}"#;
    let error = anyhow::Error::msg(text).context("guest");
    assert_eq!(tool_failure(Uuid::new_v4(), &error), (format!("error: guest: {text}"), None));
}

#[tokio::test]
async fn runtime_fault_details_only_reach_model_history() -> Result<()> {
    use unum_proto::client::{CoreToClient, TranscriptItem};
    let chats =
        crate::chat::Conversations::load(crate::db::Db::connect(&unum_test_db::fresh().await?).await?)
            .await?;
    let conv = chats.create("test", None).await?;
    let id = Uuid::new_v4();
    conv.tool_started(id, "runtime_run", &json!({}));
    let mut live = conv.open();
    let fault = unum_proto::runtime::RuntimeFault {
        code: "TOOL_CALL_LIMIT".into(),
        actual: Some(33),
        limit: Some(32),
        unit: Some("calls".into()),
    };
    let message = fault.message();
    let error = anyhow::Error::new(fault).context("private context");
    let (visible, model_only) = tool_failure(id, &error);
    assert_eq!(visible, message);
    conv.finish_tool_result(id, "provider-call", false, visible, model_only).await;
    assert!(matches!(live.events.try_recv()?, CoreToClient::ToolResult { id: tid, ok: false, output }
        if tid == id && output == message));
    assert!(matches!(conv.open().items.last(),
        Some(TranscriptItem::Tool { ok: Some(false), output: Some(output), .. }) if output == message));
    let history = conv.active_history().2;
    let detail: Value = serde_json::from_str(history.last().unwrap().content.as_deref().unwrap())?;
    assert_eq!(
        detail,
        json!({
            "code":"TOOL_CALL_LIMIT", "actual":33, "limit":32, "unit":"calls",
            "execution_id":id, "message":message, "retryable":false
        })
    );
    Ok(())
}
