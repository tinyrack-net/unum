use crate::attachments::MAX_READ_CHARS;
use anyhow::{Result, ensure};
use serde::Deserialize;
use serde_json::{Value, json};

const MAX_CONTEXT: usize = 100;

#[derive(Deserialize)]
#[serde(deny_unknown_fields)]
pub(super) struct Lines {
    start_line: Option<usize>,
    end_line: Option<usize>,
    tail: Option<usize>,
    find: Option<String>,
    context: Option<usize>,
}

pub(super) fn schema() -> Value {
    let positive = json!({"type":"integer","minimum":1});
    json!({"type":"object","additionalProperties":false,
        "description":"Numbered text. Inclusive 1-based range or last tail lines. Optional find filters within the selection.",
        "properties":{
            "start_line":positive,"end_line":positive,"tail":positive,
            "find":{"type":"string","minLength":1,"description":"Case-sensitive literal within a line."},
            "context":{"type":"integer","minimum":0,"maximum":MAX_CONTEXT,"description":"Lines before and after each find match (default 0)."}
        }
    })
}

pub(super) fn lines(bytes: Vec<u8>, selection: Lines) -> Result<String> {
    let Lines { start_line, end_line, tail, find, context } = selection;
    ensure!(tail.is_none() || (start_line.is_none() && end_line.is_none()), "Use tail or a line range");
    ensure!(tail != Some(0), "tail must be positive");
    ensure!(context.is_none() || find.is_some(), "context requires find");
    let context = context.unwrap_or_default();
    ensure!(context <= MAX_CONTEXT, "context must be at most {MAX_CONTEXT}");
    if let Some(query) = &find {
        ensure!(!query.is_empty() && !query.contains(['\n', '\r']), "find must be a nonempty single line");
    }
    let text = String::from_utf8(bytes)?;
    let total = text.lines().count();
    let start = tail.map_or(start_line.unwrap_or(1), |n| total.saturating_sub(n) + 1);
    let end = end_line.unwrap_or(usize::MAX);
    ensure!(start > 0 && end >= start, "Invalid 1-based line range");
    ensure!(start <= total.max(1), "Line outside file");
    let end = end.min(total);

    // Walk hits and output independently. Only the next hit is buffered, even for millions of lines.
    let selected = text.lines().enumerate().take(end).skip(start - 1);
    let mut hits = selected
        .clone()
        .filter_map(|(i, line)| {
            let query = find.as_deref()?;
            line.contains(query).then_some(i + 1)
        })
        .peekable();
    let mut matches = 0;
    let mut through = 0;
    let mut body = String::new();
    let mut remaining = MAX_READ_CHARS;
    let mut continuation = None;
    for (i, line) in selected {
        let number = i + 1;
        if find.is_some() {
            if hits.peek() == Some(&number) {
                hits.next();
                matches += 1;
                through = number + context;
            }
            if number > through && hits.peek().is_none_or(|&next| next > number + context) {
                continue;
            }
        }
        let prefix = format!("\n{number}: ");
        let mut copied = 0;
        if remaining >= prefix.len() {
            body.push_str(&prefix);
            remaining -= prefix.len();
            let mut chars = line.chars();
            for ch in chars.by_ref().take(remaining) {
                body.push(ch);
                copied += 1;
            }
            remaining -= copied;
            if chars.as_str().is_empty() {
                continue;
            }
        }
        // Legacy offset counts source characters, including CRLF, never the printed prefixes.
        let before = text.split_inclusive('\n').take(i).map(|s| s.chars().count()).sum::<usize>();
        continuation = Some((number, before + copied));
        break;
    }
    let mut header = format!("[lines {start}-{end} of {total}");
    if total == 0 {
        header = "[0 lines".into();
    }
    if find.is_some() {
        matches += hits.count();
        header.push_str(&format!("; matching lines: {matches}"));
    }
    if let Some((number, offset)) = continuation {
        header
            .push_str(&format!("; truncated at line {number}; continue raw with character offset {offset}"));
    }
    Ok(format!("{header}]{body}"))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn read(text: &str, spec: Value) -> Result<String> {
        lines(text.as_bytes().to_vec(), serde_json::from_value(spec)?)
    }

    #[test]
    fn ranges_and_tail_preserve_source_numbers() -> Result<()> {
        let text = "a\r\n\r\n\u{d55c}\r\nd\n";
        assert_eq!(read(text, json!({"start_line":2,"end_line":3}))?, "[lines 2-3 of 4]\n2: \n3: \u{d55c}");
        assert_eq!(read(text, json!({"tail":1}))?, "[lines 4-4 of 4]\n4: d");
        assert_eq!(read(text, json!({"tail":20}))?, read(text, json!({}))?);
        assert_eq!(read("", json!({"tail":2}))?, "[0 lines]");
        Ok(())
    }

    #[test]
    fn find_is_literal_with_merged_bounded_context() -> Result<()> {
        let text = "a\nx.\nb\nx.x.\nc\nX.\nxx";
        assert_eq!(
            read(text, json!({"find":"x.","context":1,"start_line":2}))?,
            "[lines 2-7 of 7; matching lines: 2]\n2: x.\n3: b\n4: x.x.\n5: c"
        );
        assert_eq!(read(text, json!({"find":"x.","tail":2}))?, "[lines 6-7 of 7; matching lines: 0]");
        assert_eq!(read(text, json!({"find":"x."}))?, "[lines 1-7 of 7; matching lines: 2]\n2: x.\n4: x.x.");
        Ok(())
    }

    #[test]
    fn invalid_selections() {
        for spec in [
            json!({"tail":0}),
            json!({"tail":1,"end_line":2}),
            json!({"find":""}),
            json!({"context":1}),
            json!({"find":"a","context":101}),
            json!({"find":"a\nb"}),
            json!({"start_line":0}),
            json!({"start_line":3}),
            json!({"start_line":2,"end_line":1}),
        ] {
            assert!(read("x\ny\n", spec.clone()).is_err(), "{spec}");
        }
    }

    #[test]
    fn truncation_uses_raw_unicode_offset_and_counts_later_hits() -> Result<()> {
        let text = format!("zz\r\n{}\nx", "\u{d55c}".repeat(MAX_READ_CHARS));
        let output = read(&text, json!({"start_line":2,"find":"\u{d55c}","context":1}))?;
        let (header, body) = output.split_once(']').unwrap();
        assert_eq!(body.chars().count(), MAX_READ_CHARS);
        assert!(header.ends_with(&format!("character offset {MAX_READ_CHARS}")));
        let output = read(&"x\n".repeat(MAX_READ_CHARS), json!({"find":"x"}))?;
        assert!(output.contains(&format!("matching lines: {MAX_READ_CHARS}; truncated")));
        Ok(())
    }
}
