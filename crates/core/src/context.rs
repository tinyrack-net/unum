//! Context is a projection of the append-only history, never a destructive edit.
use crate::{
    chat::{Conversation, now},
    llm::{LlmClient, Message, Overflow, ToolSpec},
    prompts::reference::{attachments, compaction, fill, goal},
};
use anyhow::{Result, bail, ensure};
use unum_proto::client::{ChatCommand, Checkpoint, ContextUsage, CoreToClient, GoalStatus, Phase};

fn summary_limit(available: usize, window: usize, model_limit: Option<usize>) -> usize {
    const MAX_SUMMARY_OUTPUT: usize = 32_768;
    available.min(window / 4).min(MAX_SUMMARY_OUTPUT).min(model_limit.unwrap_or(usize::MAX))
}

fn compact_at(budget: usize) -> usize {
    budget * 9 / 10
}
fn keep_recent(budget: usize) -> usize {
    (budget / 4).min(64_000)
}
// Initial attempt and one retry per checkpoint and model configuration.
const MAX_PROACTIVE_ATTEMPTS: usize = 2;

// Never include provider messages, response bodies or URLs in diagnostics.
fn failure_reason(err: &anyhow::Error) -> &'static str {
    if let Some(http) = err.downcast_ref::<reqwest::Error>() {
        return if http.is_timeout() { "timeout" } else { "transport" };
    }
    match err.downcast_ref::<&'static str>().copied() {
        Some("LLM response was truncated") => "truncated",
        Some("Compaction exceeded history budget") => "over_budget",
        Some("Compaction made no progress") => "no_progress",
        Some("Invalid or empty compaction response") => "invalid_response",
        Some(
            "Compaction request limit reached"
            | "Compaction depth limit reached"
            | "Summary prompt too large or context window too small"
            | "Cannot split context further",
        ) => "limit",
        _ => "other",
    }
}

fn handoff(summary: &str) -> Message {
    Message::user(fill(compaction::HANDOFF, &[("summary", summary)]))
}

pub struct Manager<'a> {
    llm: &'a LlmClient,
    system: &'a str,
    goal: Option<(Message, usize)>,
    key: [u8; 32],
    history_key: [u8; 32],
    fixed: usize,
    budget: usize,
    tokenizer: &'static tiktoken_rs::CoreBPE,
    attachments: Option<&'a crate::attachments::Attachments>,
    vision: bool,
    pub(crate) disable_audio: bool,
    totals: std::sync::Mutex<unum_proto::subagents::TokenUsage>,
}

// Bound the work of BPE on pathological long strings (e.g. generated assets).
fn count(bpe: &tiktoken_rs::CoreBPE, mut s: &str) -> usize {
    let mut total = 0;
    while !s.is_empty() {
        let (head, tail) = s.split_at(s.floor_char_boundary(4096));
        total += bpe.count_ordinary(head);
        s = tail;
    }
    total
}

pub(crate) fn prefix_cost(tokenizer: &tiktoken_rs::CoreBPE, system: &str, tools: &str) -> usize {
    count(tokenizer, system) + count(tokenizer, tools) + 32
}

pub(crate) fn tokenizer_for(model: &str) -> &'static tiktoken_rs::CoreBPE {
    tiktoken_rs::bpe_for_model(model.rsplit('/').next().unwrap_or_default())
        .unwrap_or_else(|_| tiktoken_rs::o200k_base_singleton())
}

pub(crate) fn message_cost(tokenizer: &tiktoken_rs::CoreBPE, m: &Message) -> usize {
    // The attachment references (UUIDs, original dimensions, etc.) aren't
    // sent as JSON to the model. Charge tiles instead, never base64.
    count(tokenizer, &serde_json::to_string(&m.for_token_count()).unwrap())
        + 4
        + m.media.iter().map(|i| i.tokens()).sum::<usize>()
}

pub(crate) fn summary_cost(tokenizer: &tiktoken_rs::CoreBPE, s: &str) -> usize {
    if s.is_empty() { 0 } else { message_cost(tokenizer, &handoff(s)) }
}

fn render(mut m: Message) -> String {
    m.strip_private();
    serde_json::to_string(&m).expect("serializable conversation message")
}

// Only split *between* model/tool exchanges. An oversized group can later be
// split as inert text, never as live tool messages.
fn cutoff(history: &[Message], costs: &[usize], limit: usize, manual: bool) -> usize {
    let mut end = history.len();
    let mut used = 0;
    while end > 0 {
        let mut i = end - 1;
        while i > 0 && history[i].role == "tool" {
            i -= 1;
        }
        used += costs[i..end].iter().sum::<usize>();
        if used > limit || (manual && i == 0 && end < history.len()) {
            break;
        }
        end = i;
    }
    if manual && end == 0 { history.len() } else { end }
}

pub(crate) fn history_budget(window: usize, fixed: usize) -> usize {
    let window = window.min(100_000_000);
    window.saturating_sub(fixed + window / 20 + (window / 8).min(16384))
}

impl<'a> Manager<'a> {
    #[cfg(test)]
    pub fn new(llm: &'a LlmClient, system: &'a str, tools: &[ToolSpec]) -> Result<Self> {
        Self::for_chat(None, llm, system, tools)
    }
    pub fn for_chat(
        conv: Option<&Conversation>,
        llm: &'a LlmClient,
        system: &'a str,
        tools: &[ToolSpec],
    ) -> Result<Self> {
        use sha2::{Digest, Sha256};
        let tokenizer = tokenizer_for(&llm.model);
        // Keep the original objective outside the compactable history, but never
        // promote user-provided text into system instructions.
        let anchored = conv.and_then(Conversation::anchored_goal);
        let snapshot = match anchored.as_ref().map(|(goal, _)| goal) {
            Some(g) if g.status == GoalStatus::Active => {
                fill(goal::OBJECTIVE, &[("objective", &g.objective)])
            }
            Some(g) if tools.iter().any(|t| t.function.name == "goal_get") => {
                let status = match g.status {
                    GoalStatus::Paused => "paused",
                    GoalStatus::Blocked => "blocked",
                    GoalStatus::Completed => "completed",
                    GoalStatus::Active => unreachable!(),
                };
                fill(goal::STATUS, &[("status", status)])
            }
            _ => String::new(),
        };
        let tools = serde_json::to_string(tools)?;
        let identity = Sha256::new()
            .chain_update(llm.window_key(&llm.model))
            .chain_update(llm.window.to_le_bytes())
            .chain_update(&tools);
        // Observed history already excludes the fixed goal. Version the cost basis
        // so persisted observations counting encrypted bytes cannot be reused.
        let history_key: [u8; 32] =
            identity.chain_update(b"history-v2").chain_update(system).finalize().into();
        let key = Sha256::new().chain_update(history_key).chain_update(&snapshot).finalize().into();
        let goal = anchored.filter(|_| !snapshot.is_empty()).map(|(_, at)| (Message::user(snapshot), at));
        let compute = || {
            prefix_cost(tokenizer, system, &tools)
                + goal.as_ref().map_or(0, |(m, _)| message_cost(tokenizer, m))
        };
        let fixed = conv.map_or_else(compute, |c| c.fixed_cost(key, compute));
        let mut budget = history_budget(llm.window, fixed);
        // An input-only ceiling excludes generation, so do not reserve output twice.
        if let Some(input) = llm.input_limit {
            budget = budget.min(input.saturating_sub(fixed + input / 20));
        }
        Ok(Self {
            llm,
            key,
            history_key,
            system,
            goal,
            fixed,
            budget,
            tokenizer,
            attachments: None,
            vision: true,
            disable_audio: false,
            totals: Default::default(),
        })
    }
    fn tokens(&self, s: &str) -> usize {
        count(self.tokenizer, s)
    }
    pub fn cost(&self, m: &Message) -> usize {
        message_cost(self.tokenizer, m)
    }
    pub fn account(
        &self,
        actual: &crate::llm::Usage,
        estimated_input: usize,
        reply: &Message,
    ) -> unum_proto::subagents::TokenUsage {
        let mut totals = self.totals.lock().unwrap();
        totals.input = totals.input.saturating_add(actual.input.unwrap_or(estimated_input));
        totals.output = totals.output.saturating_add(actual.output.unwrap_or_else(|| self.cost(reply)));
        totals.estimated |= actual.input.is_none() || actual.output.is_none();
        totals.clone()
    }
    fn summary_cost(&self, s: &str) -> usize {
        summary_cost(self.tokenizer, s)
    }
    // Appended messages remain estimates even after prefix calibration.
    fn usage(&self, history: usize, summary: usize) -> ContextUsage {
        ContextUsage {
            model: self.llm.model.clone(),
            window: self.llm.window,
            window_source: self.llm.window_source,
            fixed: self.fixed,
            budget: self.budget,
            compact_at: compact_at(self.budget),
            history,
            summary,
            measured: false,
        }
    }
    pub fn with_images(mut self, attachments: &'a crate::attachments::Attachments, vision: bool) -> Self {
        self.attachments = Some(attachments);
        self.vision = vision;
        self
    }

    // Resolve the image projection before budgeting, not just at inference.
    // Availability may change even while the underlying history is immutable.
    async fn projection(
        &self,
        conv: &Conversation,
        prepare: bool,
    ) -> Result<(usize, String, Vec<Message>, Vec<usize>)> {
        let tokenizer = self.tokenizer;
        let (offset, summary, mut messages, mut costs) = conv.cost_snapshot(tokenizer, prepare);
        for message in &mut messages {
            // Keep a distinct persisted role for branching and resume. All providers
            // accept untrusted input in the user channel, never as system text.
            if message.role == "subagent_report" {
                message.role = "user".into();
            }
            if message.media.is_empty() {
                continue;
            }
            let audio = self.llm.accepts_audio() && !self.disable_audio;
            if !audio && message.media.iter().any(|p| p.source.audio()) {
                message.media.retain(|p| !p.source.audio());
                let content = message.content.get_or_insert_default();
                content.push('\n');
                content.push_str(attachments::AUDIO_OMITTED);
            }
            if !self.vision {
                message.omit_visuals();
            }
            if let Some(files) = self.attachments {
                for part in std::mem::take(&mut message.media) {
                    if files.previews.contains(part.attachment)
                        || files.find(part.attachment).await?.is_some()
                    {
                        message.media.push(part);
                    } else {
                        let content = message.content.get_or_insert_default();
                        content.push('\n');
                        content.push_str(attachments::FILE_UNAVAILABLE);
                    }
                }
            }
        }
        if !costs.contains(&0) {
            return Ok((offset, summary, messages, costs));
        }
        let (messages, costs) = tokio::task::spawn_blocking(move || {
            // A preview only clones cache misses; prepare needs all messages.
            let mut pending = messages.iter();
            for (i, cost) in costs.iter_mut().enumerate() {
                if *cost == 0 {
                    let m = if prepare { &messages[i] } else { pending.next().unwrap() };
                    *cost = message_cost(tokenizer, m);
                }
            }
            (messages, costs)
        })
        .await?;
        conv.cache_costs(tokenizer, offset, &costs);
        Ok((offset, summary, messages, costs))
    }

    // The provider saw only the prefix. Add local costs for subsequent
    // messages, never charge the observed prefix twice or mark the total exact.
    fn calibrated(&self, conv: &Conversation, offset: usize, raw: usize, summary: usize) -> usize {
        if let Some(o) = conv.observation()
            && o.key == self.history_key
            && o.offset == offset
            && raw >= o.estimated
        {
            return (raw - o.estimated + o.actual).max(summary);
        }
        raw
    }
    pub fn observe(&self, conv: &Conversation, input: usize, messages: &[Message], usage: &ContextUsage) {
        // Image availability can change independently of the immutable log.
        if input <= self.fixed || input > self.llm.window || messages.iter().any(|m| !m.media.is_empty()) {
            return;
        }
        let actual = input - self.fixed;
        if actual < usage.summary {
            return;
        }
        let mut raw = usage.history;
        if let Some(o) = conv.observation()
            && o.key == self.history_key
            && raw >= o.actual
        {
            raw = raw - o.actual + o.estimated;
        }
        conv.observe(self.history_key, raw, actual);
    }
    pub async fn estimate(&self, conv: &Conversation) -> Result<ContextUsage> {
        let (offset, summary, _, costs) = self.projection(conv, false).await?;
        let summary = self.summary_cost(&summary);
        Ok(self.usage(self.calibrated(conv, offset, costs.iter().sum::<usize>() + summary, summary), summary))
    }

    pub async fn prepare(
        &self,
        conv: &Conversation,
        command: Option<&ChatCommand>,
        overflow: bool,
    ) -> Result<(Vec<Message>, ContextUsage, Option<Checkpoint>)> {
        let (offset, mut summary, history, costs) = self.projection(conv, true).await?;
        let mut summary_tokens = self.summary_cost(&summary);
        let raw = costs.iter().sum::<usize>() + summary_tokens;
        let before = self.calibrated(conv, offset, raw, summary_tokens);
        // Publish before any fallible/interruptible compaction. Until a new
        // checkpoint is durable the previous projection remains authoritative.
        conv.set_usage(self.usage(before, summary_tokens));
        let manual = command.is_some();
        let mut checkpoint = None;
        // The history budget already reserves output space and an estimation margin.
        let required = overflow || before >= self.budget;
        let budget = if overflow { self.budget.min(raw * 2 / 3) } else { self.budget };
        ensure!(
            self.budget >= 1024,
            "Not enough space for messages. Check context window, project instructions and tools."
        );
        let failures = conv
            .proactive_failure
            .lock()
            .unwrap()
            .filter(|(key, start, _)| *key == self.key && *start == offset)
            .map_or(0, |(_, _, count)| count);
        if manual || required || (before >= compact_at(budget) && failures < MAX_PROACTIVE_ATTEMPTS) {
            let tail = keep_recent(budget);
            let mut cut = cutoff(&history, &costs, tail, manual);
            if !manual && history.last().is_some_and(|m| m.role == "user") {
                cut = cut.min(history.len() - 1);
            }
            // A prior handoff is not new history. Include the tail if the
            // selected prefix alone is too small to compact manually.
            if manual && costs[..cut].iter().sum::<usize>() < 128.max(summary_tokens) {
                cut = history.len();
            }
            let recent = costs[cut..].iter().sum::<usize>();
            ensure!(
                recent < self.budget,
                "Latest message exceeds the available context. Shorten it or select a larger model."
            );
            if (manual && raw - summary_tokens < 128) || (!manual && !required && raw - recent < 128) {
                conv.notify(CoreToClient::CommandResult {
                    text: "Not enough new history to compact.".into(),
                });
            } else {
                let focus = match command {
                    Some(ChatCommand::Compact { instructions }) => instructions.as_str(),
                    _ => "",
                };
                let mut records = Vec::new();
                if !summary.is_empty() {
                    records.push(fill(compaction::PRIOR, &[("summary", &summary)]));
                }
                let mut group = String::new();
                for m in &history[..cut] {
                    if m.role != "tool" && !group.is_empty() {
                        records.push(std::mem::take(&mut group));
                    }
                    group.push_str(&render(m.clone()));
                    group.push('\n');
                }
                if !group.is_empty() {
                    records.push(group);
                }
                // The wrapped handoff must reduce both estimates and fit the actual budget.
                let room = self.budget.min(raw).min(before).saturating_sub(recent);
                let mode = if summary.is_empty() { compaction::CREATE } else { compaction::UPDATE };
                let current = if history.iter().rposition(|m| m.role == "user").is_some_and(|i| i < cut) {
                    compaction::CURRENT_TASK
                } else {
                    ""
                };
                let preferences = fill(compaction::PREFERENCES, &[("preferences", focus)]);
                let prompt = format!("{}\n{mode}\n{current}\n{preferences}", compaction::MAIN);
                let fragment = format!("{}\n{preferences}", compaction::FRAGMENT);
                let started = std::time::Instant::now();
                match self.reduce(conv, records, (&prompt, &fragment), room, required && !manual).await {
                    Ok(candidate) => {
                        summary_tokens = self.summary_cost(&candidate);
                        let after = recent + summary_tokens;
                        // A useful but small reduction must not cause an immediate compaction loop.
                        *conv.proactive_failure.lock().unwrap() = (after >= compact_at(self.budget))
                            .then_some((self.key, offset + cut, MAX_PROACTIVE_ATTEMPTS));
                        summary = candidate;
                        checkpoint = Some(Checkpoint {
                            covered_until: offset + cut,
                            summary: summary.clone(),
                            before,
                            after,
                            model: self.llm.model.clone(),
                            created_at: now(),
                            trigger: if manual {
                                "manual"
                            } else if overflow {
                                "overflow"
                            } else {
                                "auto"
                            }
                            .into(),
                        });
                    }
                    Err(err) if !manual && !required => {
                        *conv.proactive_failure.lock().unwrap() = Some((self.key, offset, failures + 1));
                        tracing::warn!(
                            before,
                            budget,
                            conversation_id = %conv.id,
                            attempt = failures + 1,
                            reason = failure_reason(&err),
                            failed_at = now(),
                            elapsed_ms = started.elapsed().as_millis() as u64,
                            "Skipping failed proactive compaction"
                        );
                        conv.progress(Phase::Preparing, None);
                    }
                    Err(err) => return Err(err),
                }
            }
        }
        // Users may switch every text off; some providers reject an empty one.
        let mut messages = vec![];
        if !self.system.is_empty() {
            messages.push(Message::system(self.system.to_owned()));
        }
        if !summary.is_empty() {
            messages.push(handoff(&summary));
        }
        // Advance only after a valid replacement exists. A skipped checkpoint
        // must include both the prior handoff and every live tool exchange.
        let skip = checkpoint.as_ref().map_or(0, |c| c.covered_until - offset);
        // Compaction can consume the anchor. In that case project once just
        // after the handoff, before the retained (tool-group aligned) suffix.
        let start = messages.len();
        messages.extend(history.into_iter().skip(skip));
        if let Some((goal, anchor)) = &self.goal {
            let at = anchor.saturating_sub(offset + skip).min(messages.len() - start);
            messages.insert(start + at, goal.clone());
        }
        let usage = self.usage(checkpoint.as_ref().map_or(before, |c| c.after), summary_tokens);
        Ok((messages, usage, checkpoint))
    }

    fn pack(tokenizer: &tiktoken_rs::CoreBPE, records: Vec<String>, limit: usize) -> Result<Vec<String>> {
        let mut chunks = vec![];
        let mut current = String::new();
        let mut used = 0;
        for record in records {
            let mut s = record.as_str();
            while !s.is_empty() {
                let mut n = s.len().min(limit * 6);
                n = s.floor_char_boundary(n);
                while count(tokenizer, &s[..n]) + 2 > limit {
                    n = s.floor_char_boundary(n / 2);
                }
                ensure!(n > 0, "Cannot split context further");
                let cost = count(tokenizer, &s[..n]) + 2;
                if used + cost > limit {
                    chunks.push(std::mem::take(&mut current));
                    used = 0;
                }
                current.push_str(&s[..n]);
                current.push('\n');
                used += cost;
                s = &s[n..];
            }
        }
        if !current.is_empty() {
            chunks.push(current);
        }
        Ok(chunks)
    }

    async fn reduce(
        &self,
        conv: &Conversation,
        mut records: Vec<String>,
        (prompt, fragment): (&str, &str),
        room: usize,
        recover: bool,
    ) -> Result<String> {
        ensure!(
            room > 1 && !records.is_empty(),
            "No room for a summary; increase context window or shorten the latest message."
        );
        // Leave the usual output reserve and message framing space. Split only
        // when the rendered input cannot fit, or the provider rejects its size.
        let window = self.llm.window.min(100_000_000);
        let framing = self.tokens(prompt).max(self.tokens(fragment)) + 128;
        let mut limit = window.saturating_sub(framing + (window / 8).min(16384));
        if let Some(input) = self.llm.input_limit {
            limit = limit.min(input.saturating_sub(framing + input / 20));
        }
        let mut calls = 0;
        let mut replans = 0;
        for level in 1..=12 {
            ensure!(limit >= 256, "Summary prompt too large or context window too small");
            let tokenizer = self.tokenizer;
            let chunks = tokio::task::spawn_blocking(move || Self::pack(tokenizer, records, limit)).await??;
            let parts = chunks.len();
            calls += parts;
            ensure!(parts > 0 && calls <= 256, "Compaction request limit reached");
            let system = Message::system(if parts == 1 { prompt } else { fragment });
            let summarize = async |i: usize| -> Result<String> {
                conv.progress(Phase::Compacting, Some(&format!("{level} · {}/{parts}", i + 1)));
                let available = window.saturating_sub(framing + self.tokens(&chunks[i]));
                ensure!(available > 0, "Summary prompt too large or context window too small");
                let (reply, actual) = self
                    .llm
                    .chat_stream(
                        &[system.clone(), Message::user(&chunks[i])],
                        &[],
                        Some(summary_limit(available, window, self.llm.known_output_limit())),
                        |_| {},
                        |_| {},
                        |_| {},
                    )
                    .await?;
                self.account(&actual, self.cost(&system) + self.tokens(&chunks[i]), &reply);
                let text = reply.content.unwrap_or_default();
                ensure!(
                    reply.tool_calls.is_empty() && !text.trim().is_empty(),
                    "Invalid or empty compaction response"
                );
                Ok(text)
            };
            let result: Result<Vec<String>> = async {
                let mut answers = Vec::new();
                for i in (0..parts).step_by(2) {
                    if i + 1 < parts {
                        let (a, b) = tokio::try_join!(summarize(i), summarize(i + 1))?;
                        answers.extend([a, b]);
                    } else {
                        answers.push(summarize(i).await?);
                    }
                }
                Ok(answers)
            }
            .await;
            let summaries = match result {
                Err(e) if e.is::<Overflow>() => {
                    limit /= 2;
                    records = chunks;
                    continue;
                }
                r => r?,
            };
            let output = summaries.iter().map(|s| self.tokens(s)).sum::<usize>();
            let input = chunks.iter().map(|s| self.tokens(s)).sum::<usize>();
            // Only the complete handoff can be committed, never a fragment.
            let fits = parts == 1 && self.summary_cost(&summaries[0]) < room;
            tracing::info!(conversation_id = %conv.id, level, parts, input, output, room, fits, "Compaction pass");
            if fits {
                return Ok(summaries.into_iter().next().unwrap());
            }
            // Do not recursively summarize an ordinary oversized answer. Let the
            // checkpoint-level retry limit govern the next automatic attempt.
            if parts == 1 && level == 1 && !recover && output < input {
                bail!("Compaction exceeded history budget");
            }
            if parts == 1 || output >= input {
                // Repartition the inputs, not the inflated replies. Keep the
                // same depth and call caps; never retry transport failures.
                let smaller = (limit.min(input) / 2).max(256);
                ensure!(
                    recover && replans < 2 && smaller < limit && smaller < input,
                    "Compaction made no progress"
                );
                replans += 1;
                limit = smaller;
                records = chunks;
                continue;
            }
            records = summaries;
        }
        bail!("Compaction depth limit reached")
    }
}

#[cfg(test)]
mod tests;

#[cfg(test)]
mod accounting_tests {
    use super::*;
    use crate::{chat::Conversations, db::Db, llm::MediaPart};

    #[tokio::test]
    async fn vision_projection_is_shared_by_estimate_prepare_and_cutoff() -> Result<()> {
        let conv = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?)
            .await?
            .create("test", None)
            .await?;
        let llm = LlmClient::new(String::new(), None, "test".into());
        let mut manager = Manager::new(&llm, "system", &[])?;
        let mut user = Message::user("photo");
        let text = manager.cost(&user);
        user.media.push(MediaPart {
            source: Default::default(),
            attachment: uuid::Uuid::new_v4(),
            mime: "image/png".into(),
            width: 1024,
            height: 1024,
            data: None,
        });
        let expected = text + user.media[0].tokens();
        conv.commit_reply(&user).await?;
        assert_eq!(manager.estimate(&conv).await?.history, expected);
        let (messages, usage, _) = manager.prepare(&conv, None, false).await?;
        assert_eq!(usage.history, expected);
        assert_eq!(cutoff(&messages[1..], &[usage.history], expected - 1, false), 1);
        manager.vision = false;
        let fallback = manager.cost(&user.without_images());
        assert!(fallback < expected);
        assert_eq!(manager.estimate(&conv).await?.history, fallback);
        let (messages, usage, _) = manager.prepare(&conv, None, false).await?;
        assert!(messages[1].media.is_empty());
        assert_eq!(usage.history, fallback);
        assert_eq!(conv.active_history().2[0].media.len(), 1);
        Ok(())
    }

    #[tokio::test]
    async fn provider_input_is_not_a_measurement_of_the_next_turn() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let conv = Conversations::load(db.clone()).await?.create("test", None).await?;
        let llm = LlmClient::new(String::new(), None, "test".into());
        let manager = Manager::new(&llm, "system", &[])?;
        conv.commit_reply(&Message::user("hello")).await?;
        let (messages, initial, _) = manager.prepare(&conv, None, false).await?;
        manager.observe(&conv, initial.fixed + 42, &messages, &initial);
        let reply = Message::assistant("ready");
        let totals = manager.account(&crate::llm::Usage { input: Some(12345), output: Some(4) }, 0, &reply);
        assert_eq!(totals.input, 12345);
        conv.commit_reply(&reply).await?;
        let usage = conv.open().usage.unwrap();
        assert!(!usage.measured);
        assert_eq!(usage.history, 42 + manager.cost(&reply));
        assert_eq!(manager.estimate(&conv).await?.history, usage.history);
        let restored = Conversations::load(db).await?.get(conv.id).await?.unwrap();
        assert_eq!(manager.estimate(&restored).await?.history, usage.history);
        let (messages, next, _) = manager.prepare(&conv, None, false).await?;
        assert_eq!(next.history, usage.history);
        manager.observe(&conv, next.fixed + 21, &messages, &next);
        assert_eq!(manager.estimate(&conv).await?.history, 21);
        let other = Manager::new(&llm, "changed", &[])?;
        assert_eq!(other.estimate(&conv).await?.history, initial.history + manager.cost(&reply));
        Ok(())
    }
}
