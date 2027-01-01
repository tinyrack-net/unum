//! Resolve all edits against one immutable UTF-8 snapshot before storing any bytes.
use super::{Attachments, MAX_FILE_BYTES, clean_name, sniff};
use anyhow::{Context, Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};
use uuid::Uuid;

const MAX_EDITS: usize = 128;
const MAX_RANGES: usize = 100_000;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct Write {
    name: String,
    text: String,
}

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
struct EditRequest {
    id: Uuid,
    name: Option<String>,
    edits: Vec<Edit>,
}

#[derive(Deserialize)]
#[serde(untagged, deny_unknown_fields)]
enum Edit {
    Replace {
        old: String,
        new: String,
        #[serde(default)]
        all: bool,
    },
    Lines {
        start_line: usize,
        end_line: Option<usize>,
        text: String,
    },
    Insert {
        after_line: usize,
        text: String,
    },
    Append {
        append: String,
    },
}

fn is_text(mime: &str) -> bool {
    mime.starts_with("text/") || mime == "application/json"
}

impl Attachments {
    async fn save_text(&self, name: &str, text: String, authored: bool) -> Result<Value> {
        ensure!(!name.trim().is_empty(), "missing file name");
        ensure!(text.len() <= MAX_FILE_BYTES, "File exceeds attachment limit");
        ensure!(is_text(sniff(&clean_name(name), text.as_bytes())), "expected UTF-8 text without NUL bytes");
        let lines = text.lines().count();
        let file = self.stage_draft(name, text.into_bytes(), authored).await?;
        Ok(json!({"id":file.id,"name":file.name,"size":file.size,"lines":lines}))
    }

    pub(crate) async fn write_text(&self, args: &Value) -> Result<Value> {
        let request = Write::deserialize(args)?;
        self.save_text(&request.name, request.text, true).await
    }

    pub(crate) async fn edit_text(&self, args: &Value) -> Result<Value> {
        let edits = args["edits"].as_array().context("expected edits array")?;
        ensure!((1..=MAX_EDITS).contains(&edits.len()), "expected 1 to {MAX_EDITS} edits");
        for item in std::iter::once(args).chain(edits) {
            let fields = item.as_object().context("expected edit arguments")?;
            ensure!(!fields.values().any(Value::is_null), "omit unused fields");
        }
        let EditRequest { id, name, edits } = EditRequest::deserialize(args)?;
        let file = self.accessible(id).await?;
        let authored = self.authored(id).await?;
        ensure!(is_text(&file.mime), "not a text file");
        let bytes = self.bytes(id).await?;
        let count = edits.len();
        let text = tokio::task::spawn_blocking(move || apply(std::str::from_utf8(&bytes)?, edits)).await??;
        let mut result = self.save_text(name.as_deref().unwrap_or(&file.name), text, authored).await?;
        result["edits_applied"] = json!(count);
        Ok(result)
    }
}

// Index only requested boundaries: even a 32 MiB file of blank lines uses
// O(number of edits) auxiliary memory. Boundary 0 precedes the first line.
fn boundaries(source: &str, edits: &[Edit]) -> Result<std::collections::BTreeMap<usize, usize>> {
    let mut offsets = std::collections::BTreeMap::new();
    for edit in edits {
        match *edit {
            Edit::Lines { start_line, end_line, .. } => {
                let end = end_line.unwrap_or(start_line);
                ensure!(start_line > 0 && start_line <= end, "invalid 1-based line range");
                offsets.insert(start_line - 1, 0);
                offsets.insert(end, 0);
            }
            Edit::Insert { after_line, .. } => {
                offsets.insert(after_line, 0);
            }
            _ => {}
        }
    }
    let mut lines = source.split_inclusive('\n');
    let (mut line, mut offset) = (0, 0);
    for (&target, value) in &mut offsets {
        while line < target {
            offset += lines.next().context("line outside file")?.len();
            line += 1;
        }
        *value = offset;
    }
    Ok(offsets)
}

fn apply(source: &str, edits: Vec<Edit>) -> Result<String> {
    let offsets = boundaries(source, &edits)?;
    // Adopt the first line ending for supplied text. Unedited bytes (including
    // mixed line endings) are copied directly, never reserialized.
    let eol =
        if source.split_once('\n').is_some_and(|(line, _)| line.ends_with('\r')) { "\r\n" } else { "\n" };
    let normalize = |s: String| {
        if !s.contains('\n') {
            return s;
        }
        let lf = s.replace("\r\n", "\n");
        if eol == "\n" { lf } else { lf.replace('\n', eol) }
    };
    let mut ranges = Vec::new();
    // A single replacement may be reused by many matches; don't duplicate
    // replacement bytes until the final output size has been checked.
    let mut replacements = Vec::new();
    for (index, edit) in edits.into_iter().enumerate() {
        let replacement = match edit {
            Edit::Replace { old, new, all } => {
                let old = normalize(old);
                ensure!(!old.is_empty(), "edits[{index}]: old must not be empty");
                let mut matches = source.match_indices(&old);
                let (first, _) = matches.next().with_context(|| format!("edits[{index}]: old not found"))?;
                ranges.push((first, first + old.len(), index));
                if all {
                    for (at, _) in matches {
                        ensure!(ranges.len() < MAX_RANGES, "too many matches");
                        ranges.push((at, at + old.len(), index));
                    }
                } else {
                    ensure!(
                        source.rfind(&old) == Some(first),
                        "edits[{index}]: ambiguous old; use all or provide more context"
                    );
                }
                normalize(new)
            }
            Edit::Lines { start_line, end_line, text } => {
                let start = offsets[&(start_line - 1)];
                let end = offsets[&end_line.unwrap_or(start_line)];
                ranges.push((start, end, index));
                let mut text = normalize(text);
                if !text.is_empty() && source[..end].ends_with('\n') && !text.ends_with('\n') {
                    text.push_str(eol);
                }
                text
            }
            Edit::Insert { after_line, text } => {
                ensure!(!text.is_empty(), "edits[{index}]: empty insertion");
                let at = offsets[&after_line];
                ranges.push((at, at, index));
                let mut text = normalize(text);
                if at > 0 && !source[..at].ends_with('\n') {
                    text.insert_str(0, eol);
                } else if !source.is_empty() && !text.ends_with('\n') {
                    text.push_str(eol);
                }
                text
            }
            Edit::Append { append } => {
                ensure!(!append.is_empty(), "edits[{index}]: empty append");
                ranges.push((source.len(), source.len(), index));
                normalize(append)
            }
        };
        ensure!(ranges.len() <= MAX_RANGES, "too many matches");
        replacements.push(replacement);
    }
    ranges.sort_unstable();
    let mut cursor = 0;
    let mut size = 0;
    let mut insertion = None;
    for &(start, end, index) in &ranges {
        ensure!(
            start >= cursor && !(start == end && insertion == Some(start)),
            "overlapping edits at edits[{index}]"
        );
        insertion = (start == end).then_some(start);
        size += start - cursor + replacements[index].len();
        ensure!(size <= MAX_FILE_BYTES, "File exceeds attachment limit");
        cursor = end;
    }
    size += source.len() - cursor;
    ensure!(size <= MAX_FILE_BYTES, "File exceeds attachment limit");
    let mut out = String::with_capacity(size);
    cursor = 0;
    for (start, end, index) in ranges {
        out.push_str(&source[cursor..start]);
        out.push_str(&replacements[index]);
        cursor = end;
    }
    out.push_str(&source[cursor..]);
    Ok(out)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::db::Db;
    use std::sync::Arc;

    fn edit(source: &str, edits: Value) -> Result<String> {
        apply(source, serde_json::from_value(edits)?)
    }

    #[test]
    fn edits_use_original_coordinates_and_preserve_line_endings() -> Result<()> {
        for eol in ["\n", "\r\n"] {
            let source = "one\ntwo\nthree\nfour\nfive\nsix".replace('\n', eol);
            let edits = json!([
                {"append":"!\n"}, {"start_line":3,"end_line":4,"text":""},
                {"start_line":2,"text":"one\nextra"}, {"old":"one","new":"first"},
                {"after_line":0,"text":"header"}, {"after_line":2,"text":"inserted"},
                {"old":"five\nsix","new":"last"}
            ]);
            assert_eq!(
                edit(&source, edits)?,
                "header\nfirst\none\nextra\ninserted\nlast!\n".replace('\n', eol)
            );
        }
        assert_eq!(edit("a\nb", json!([{"after_line":2,"text":"c"}]))?, "a\nb\nc");
        assert_eq!(edit("a\n", json!([{"after_line":1,"text":"b"}]))?, "a\nb\n");
        assert_eq!(edit("", json!([{"after_line":0,"text":"x"}]))?, "x");
        assert_eq!(edit("a\n", json!([{"start_line":1,"text":""}]))?, "");
        assert_eq!(edit("x.x", json!([{"old":"x","new":"xx","all":true}]))?, "xx.xx");
        assert_eq!(edit("a\r\nb\nc", json!([{"append":"!"}]))?, "a\r\nb\nc!");
        Ok(())
    }

    #[test]
    fn reject_invalid_ambiguous_overlapping_or_oversized_edits() {
        for edits in [
            json!([{"old":"a","new":""}]),
            json!([{"old":"aa","new":"x"}]),
            json!([{"old":"missing","new":"","all":true}]),
            json!([{"old":"","new":"x"}]),
            json!([{"start_line":2,"end_line":1,"text":""}]),
            json!([{"start_line":0,"text":""}]),
            json!([{"start_line":3,"text":""}]),
            json!([{"after_line":3,"text":"x"}]),
            json!([{"after_line":0,"text":"x","append":"y"}]),
            json!([{"append":"x"},{"append":"y"}]),
            json!([{"old":"a","new":"b","all":true},{"start_line":1,"text":""}]),
            json!([{"start_line":1,"end_line":2,"text":"x"},{"after_line":1,"text":"y"}]),
        ] {
            assert!(edit("aaa\nb\n", edits.clone()).is_err(), "{edits}");
        }
        assert!(edit(&"x".repeat(8193), json!([{"old":"x","new":"y".repeat(4096),"all":true}])).is_err());
    }

    async fn setup() -> Result<(Attachments, Uuid, Uuid)> {
        let a = Attachments::new(
            Db::connect(&unum_test_db::fresh().await?).await?,
            Arc::new(object_store::memory::InMemory::new()),
        );
        let chats = crate::chat::Conversations::load(a.db.clone()).await?;
        let chat = chats.create("Current", None).await?.id;
        let other = chats.create("Other", None).await?.id;
        Ok((a, chat, other))
    }

    #[tokio::test]
    async fn drafts_are_immutable_and_unlisted_until_publication() -> Result<()> {
        let (a, chat, other) = setup().await?;
        let original = "\u{d55c}\r\nabc";
        let draft = a.write_text(&json!({"name":"a.md","text":original})).await?;
        let id: Uuid = serde_json::from_value(draft["id"].clone())?;
        assert_eq!(draft, json!({"name":"a.md","size":8,"lines":2,"id":id}));
        assert!(a.published(id).await.is_err());
        assert!(a.get(chat, id).await.is_err());
        for refs in [vec![], vec![id]] {
            assert!(
                Attachments::reserve(&mut *a.db.pool.acquire().await?, a.db.owner, chat, &[id], &refs, true)
                    .await
                    .is_err()
            );
        }
        assert!(a.scoped(Uuid::new_v4()).accessible(id).await.is_err());
        let args = json!({"id":id,"name":"b.txt","edits":[{"start_line":2,"text":"xyz"}]});
        let result = a.edit_text(&args).await?;
        let copy: Uuid = serde_json::from_value(result["id"].clone())?;
        assert_ne!(copy, id);
        assert_eq!(result, json!({"id":copy,"name":"b.txt","size":8,"lines":2,"edits_applied":1}));
        assert_eq!(a.bytes(copy).await?, "\u{d55c}\r\nxyz".as_bytes());
        assert_eq!(a.bytes(id).await?, original.as_bytes());
        assert!(a.edit_text(&json!({"id":id,"edits":[{"append":"!"},{"old":"!","new":"?"}]})).await.is_err());
        assert!(a.write_text(&json!({"name":"bad","text":"\0"})).await.is_err());
        let rows: i64 = sqlx::query_scalar("SELECT COUNT(*) FROM attachments").fetch_one(&a.db.pool).await?;
        assert_eq!(rows, 2);
        assert!(a.timeline().await?.transfers.is_empty());
        // Any chat of the owner can send a draft, and a second one re-shares it.
        for target in [other, chat] {
            Attachments::publish(&mut *a.db.pool.acquire().await?, a.db.owner, target, id).await?;
        }
        assert_eq!(a.accessible(id).await?, a.published(id).await?);
        assert_eq!(a.timeline().await?.transfers.len(), 2);
        a.remove(id).await?;
        assert!(a.accessible(id).await.is_err());
        assert!(!a.authored(id).await?);
        assert!(a.edit_text(&args).await.is_err());
        Ok(())
    }

    #[tokio::test]
    async fn drafts_outlive_their_chat_and_the_pending_sweep() -> Result<()> {
        let (a, chat, _) = setup().await?;
        let queued = a.upload("user.txt", vec![65]).await?.id;
        Attachments::reserve(&mut *a.db.pool.acquire().await?, a.db.owner, chat, &[queued], &[], true)
            .await?;
        let staged = a.stage("staged.txt", vec![65]).await?.id;
        let abandoned = a.upload("abandoned.txt", vec![65]).await?.id;
        for id in [staged, queued, abandoned] {
            assert!(a.accessible(id).await.is_err());
        }
        let binary = a.stage_draft("draft.bin", vec![0], false).await?.id;
        assert!(a.edit_text(&json!({"id":binary,"edits":[{"append":"x"}]})).await.is_err());
        let draft = a.write_text(&json!({"name":"a.txt","text":"a"})).await?;
        let draft: Uuid = serde_json::from_value(draft["id"].clone())?;
        sqlx::query("UPDATE attachments SET created_at=0").execute(&a.db.pool).await?;
        a.set_days(7).await?;
        assert_eq!(a.expire().await?, 2);
        for id in [staged, abandoned] {
            assert!(a.find(id).await?.is_none());
        }
        assert!(!a.discard(draft).await?);
        sqlx::query("DELETE FROM conversations").execute(&a.db.pool).await?;
        a.expire().await?;
        assert_eq!(a.bytes(a.accessible(draft).await?.id).await?, b"a");
        Ok(())
    }

    #[tokio::test]
    async fn only_text_written_by_the_agent_is_authored() -> Result<()> {
        let (a, chat, _) = setup().await?;
        let upload = a.upload("page.html", b"<p>user</p>".to_vec()).await?.id;
        a.claim(chat, &[upload]).await?;
        let output = a.deliver(chat, "env.html", b"<p>env</p>".to_vec()).await?.id;
        let written = a.write_text(&json!({"name":"a.html","text":"<p>agent</p>"})).await?;
        let written: Uuid = serde_json::from_value(written["id"].clone())?;
        for (id, expected) in [(upload, false), (output, false), (written, true)] {
            assert_eq!(a.authored(id).await?, expected);
            let copy = a.edit_text(&json!({"id":id,"edits":[{"append":"<script>1</script>"}]})).await?;
            assert_eq!(a.authored(serde_json::from_value(copy["id"].clone())?).await?, expected);
        }
        assert!(!a.scoped(Uuid::new_v4()).authored(written).await?);
        Ok(())
    }
}
