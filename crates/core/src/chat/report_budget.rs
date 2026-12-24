//! Only project reports for delivery. The durable Run and pending inbox are not edited.
use super::{Conversation, Message, State, TranscriptItem};
use crate::{context, llm::catalog};
use serde_json::{Value, json};

pub(super) struct Budget {
    model: String,
    tokens: usize,
}

impl Budget {
    pub(super) fn new(st: &State) -> Self {
        let (model, available) = if let Some(u) = &st.stored.usage {
            let free = u.budget.saturating_sub(u.history);
            (u.model.clone(), (u.budget / 5).min(free / 2))
        } else {
            // Idle admission can precede the first context projection (including after restart).
            let route = st.stored.items.iter().rev().find_map(|item| match item {
                TranscriptItem::User { route, .. } => route.as_ref(),
                _ => None,
            });
            let model = route.map(|r| r.model.clone()).unwrap_or_default();
            let window = route
                .and_then(|r| r.context_window)
                .or_else(|| catalog::known_window(&model))
                .unwrap_or(catalog::FALLBACK_WINDOW);
            (model, context::history_budget(window, 0) / 5)
        };
        Self { model, tokens: available }
    }

    // Price the whole provider message, including JSON escaping, not each worker independently.
    fn fits(&self, text: &str, tool: bool) -> bool {
        if text.len() > self.tokens * 16 {
            return false;
        }
        let message = if tool {
            Message::tool("00000000-0000-0000-0000-000000000000", text)
        } else {
            Message::user(text)
        };
        context::message_cost(context::tokenizer_for(&self.model), &message) <= self.tokens
    }

    pub(super) fn render(&self, mut data: Value, prefix: &str) -> String {
        let key = if data.is_array() {
            None
        } else if data.get("results").is_some() {
            Some("results")
        } else {
            Some("reports")
        };
        let rows = match key {
            None => &data,
            Some(k) => &data[k],
        };
        let Some(items) = rows.as_array() else { return format!("{prefix}{data}") };
        let mut candidates = items
            .iter()
            .enumerate()
            .filter_map(|(i, row)| {
                row["id"].as_str()?;
                let text = row["summary"].as_str()?;
                // Replacing a tiny summary with paging metadata would only cost more.
                (text.len() > 160).then_some((text.len(), i))
            })
            .collect::<Vec<_>>();
        candidates.sort_unstable_by_key(|&(len, _)| len);
        let mut bytes = candidates.iter().map(|&(len, _)| len).sum::<usize>();
        // Keep small reports intact when a single outlier would crowd them out.
        // Never run the tokenizer on unbounded input or silently drop a run ID.
        let mut check_at = candidates.len();
        loop {
            if candidates.len() <= check_at && bytes <= self.tokens * 16 {
                let output = format!("{prefix}{data}");
                if candidates.is_empty() || self.fits(&output, prefix.is_empty()) {
                    return output;
                }
                // Synchronous fan-out is unbounded. Reprice geometrically for large batches.
                check_at = candidates.len().saturating_sub((candidates.len() / 4).max(1));
            }
            let Some((len, i)) = candidates.pop() else { return format!("{prefix}{data}") };
            bytes -= len;
            let row = match key {
                Some(k) => &mut data[k][i],
                None => &mut data[i],
            };
            let text = row["summary"].take();
            row["chars"] = json!(text.as_str().unwrap().chars().count());
            row["bytes"] = json!(len);
            row["truncated"] = json!(true);
            row["summary"] = json!(
                "Full result: subagent_read({id,offset,limit}); offset (zero-based) and limit count Unicode characters."
            );
        }
    }
}

impl Conversation {
    pub(crate) fn budget_results(&self, output: String) -> String {
        match serde_json::from_str::<Value>(&output) {
            Ok(data) if data["results"].is_array() => self.report_output(data),
            _ => output,
        }
    }

    pub(super) fn report_output(&self, data: Value) -> String {
        self.with(|st| Budget::new(st)).render(data, "")
    }
}
