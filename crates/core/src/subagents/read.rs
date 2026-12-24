use super::*;

#[derive(serde::Deserialize)]
#[serde(deny_unknown_fields)]
struct Read {
    id: Uuid,
    #[serde(default)]
    offset: usize,
    limit: Option<usize>,
}

pub(crate) async fn read(conv: &Conversation, args: &Value) -> Result<String> {
    let Read { id, offset, limit } = serde_json::from_value(args.clone())?;
    let run = match conv.inspect_run(id) {
        Some((run, _)) => run,
        None => conv.saved_run(id).await?.context("Unknown run in this conversation")?,
    };
    ensure!(!run.status.active(), "Run is not finished");
    let result = run.result.context("No saved report")?;
    page(id, &result, offset, limit.unwrap_or(4096))
}

fn page(id: Uuid, text: &str, offset: usize, limit: usize) -> Result<String> {
    ensure!((1..=32768).contains(&limit), "Read 1 to 32768 characters per page");
    let chars = text.chars().count();
    ensure!(offset <= chars, "Offset exceeds report length ({chars} characters)");
    let end = chars.min(offset.saturating_add(limit));
    let part: String = text.chars().skip(offset).take(end - offset).collect();
    Ok(json!({"id":id,"text":part,"offset":offset,"chars":chars,"bytes":text.len(),"next_offset":(end < chars).then_some(end)}).to_string())
}

#[test]
fn lossless_unicode_pages() -> Result<()> {
    let id = Uuid::new_v4();
    let text = "😀한글\n\"".repeat(9000);
    let mut result = String::new();
    let mut offset = 0;
    loop {
        let value: Value = serde_json::from_str(&page(id, &text, offset, 4096)?)?;
        result.push_str(value["text"].as_str().unwrap());
        let Some(next) = value["next_offset"].as_u64() else { break };
        offset = next as usize;
    }
    assert_eq!(text, result);
    assert!(page(id, &text, usize::MAX, 1).is_err());
    assert!(page(id, &text, 0, 0).is_err());
    Ok(())
}
