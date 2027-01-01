//! Both streams append except for marked transcript edits and explicit turn replacements.
//! The save mutex serializes writers, not live updates. Acknowledge only the
//! versions actually written, and only after commit (including cancellation).
use super::*;
use futures::TryStreamExt;
use sqlx::{AnyConnection, any::AnyRow};

#[derive(Default)]
pub(super) struct Progress {
    pub(super) total: UsageTotal,
    pub(super) branch_source: Option<Uuid>,
    pub(super) replacing: bool,
    pub(super) history_base: usize,
    pub(super) item_base: usize,
    pub(super) turn_base: usize,
    pub(super) handoff: Option<(usize, String)>,
    turns: usize,
    history: usize,
    items: usize,
    generation: u64,
    dirty: HashMap<usize, u64>,
}

pub(super) struct Delta {
    inherited: Option<(Uuid, Vec<Uuid>)>,
    replace_from: Option<usize>,
    edits: Vec<usize>,
    pub history: usize,
    pub items: usize,
    generation: u64,
    turns: usize,
    rows: Vec<Entry>,
}

struct Entry {
    stream: &'static str,
    position: usize,
    payload: String,
    turn: Option<i64>,
    checkpoint: Option<i64>,
    run: Option<String>,
    search: Option<String>,
    files: Vec<Uuid>,
}

impl Entry {
    fn item(position: usize, item: &TranscriptItem, turns: &mut usize) -> Result<Self> {
        let mut row = Self {
            stream: "items",
            position,
            payload: serde_json::to_string(item)?,
            turn: None,
            checkpoint: None,
            run: None,
            files: Vec::new(),
            search: Some(match item {
                TranscriptItem::User { text, .. } => super::search::search_text("user", Some(text)),
                TranscriptItem::Assistant { text, .. } => super::search::search_text("assistant", Some(text)),
                _ => String::new(),
            }),
        };
        match item {
            TranscriptItem::User { attachments, .. } => {
                row.files.extend(attachments.iter().map(|a| a.id));
                row.turn = Some(*turns as i64);
                *turns += 1;
            }
            TranscriptItem::AssistantAttachment { file } => row.files.push(file.id),
            TranscriptItem::Compacted { checkpoint } => {
                row.checkpoint = Some(checkpoint.covered_until as i64)
            }
            TranscriptItem::Subagent { run } => row.run = Some(run.id.to_string()),
            _ => {}
        }
        Ok(row)
    }
}

impl Progress {
    pub(super) fn for_items(items: &[TranscriptItem]) -> Self {
        let mut progress = Self::default();
        usage::restore(&mut progress.total, items);
        progress
    }

    // The retained prefix is already on disk. Rewrite just the prompt unless
    // there are unsaved edits.
    pub(super) fn replacement(&self, stored: &Stored) -> Self {
        let mut progress = Self { replacing: true, ..Self::for_items(&stored.items) };
        if self.dirty.is_empty() && self.items >= stored.items.len() && self.history >= stored.history.len() {
            progress.items = stored.items.len() - 1;
            progress.history = stored.history.len() - 1;
            progress.turns = users(&stored.items[..progress.items]);
        }
        progress
    }

    pub fn mark(&mut self, index: usize) {
        self.generation += 1;
        self.dirty.insert(index, self.generation);
    }

    pub fn snapshot(&self, stored: &Stored, extra: &[TranscriptItem]) -> Result<Delta> {
        let mut rows = Vec::new();
        let mut turns = self.turns;
        for (i, message) in stored.history[self.history - self.history_base..].iter().enumerate() {
            rows.push(Entry {
                stream: "history",
                position: self.history + i,
                payload: serde_json::to_string(message)?,
                turn: None,
                checkpoint: None,
                run: None,
                search: None,
                files: Vec::new(),
            });
        }
        let mut edits = Vec::new();
        for &i in self.dirty.keys().filter(|&&i| i + self.item_base < self.items) {
            // User entries are immutable; only tool, summary, request and subagent entries change.
            anyhow::ensure!(!matches!(stored.items[i], TranscriptItem::User { .. }), "user record changed");
            edits.push(self.item_base + i);
            rows.push(Entry::item(self.item_base + i, &stored.items[i], &mut turns)?);
        }
        for (i, item) in stored.items[self.items - self.item_base..].iter().chain(extra).enumerate() {
            rows.push(Entry::item(self.items + i, item, &mut turns)?);
        }
        Ok(Delta {
            inherited: self.branch_source.map(|source| {
                let mut ids = Vec::new();
                for item in &stored.items {
                    match item {
                        TranscriptItem::User { attachments, .. } => {
                            ids.extend(attachments.iter().map(|a| a.id))
                        }
                        TranscriptItem::AssistantAttachment { file } => ids.push(file.id),
                        _ => {}
                    }
                }
                ids.sort_unstable();
                ids.dedup();
                (source, ids)
            }),
            replace_from: self.replacing.then_some(self.items),
            edits,
            turns,
            history: self.history_base + stored.history.len(),
            items: self.item_base + stored.items.len() + extra.len(),
            generation: self.generation,
            rows,
        })
    }

    pub fn committed(&mut self, delta: &Delta) {
        self.branch_source = None;
        self.replacing = false;
        self.turns = delta.turns;
        self.history = delta.history;
        self.items = delta.items;
        self.dirty.retain(|_, version| *version > delta.generation);
    }
}

impl Delta {
    // A wait may already have been checkpointed while the worker was active.
    // Replace the pending row even if it is not part of this append delta.
    pub(super) fn stage_wait(&mut self, st: &State, tool: Uuid, result: &str) -> Result<()> {
        let (i, item) = st
            .stored
            .items
            .iter()
            .enumerate()
            .rev()
            .find(|(_, item)| matches!(item, TranscriptItem::Tool { id, ok: None, .. } if *id == tool))
            .context("Missing pending wait")?;
        let mut item = item.clone();
        if let TranscriptItem::Tool { ok, output, .. } = &mut item {
            *ok = Some(true);
            *output = Some(result.into());
        }
        let pos = st.persisted.item_base + i;
        self.rows.retain(|r| r.stream != "items" || r.position != pos);
        self.rows.push(Entry::item(pos, &item, &mut self.turns)?);
        Ok(())
    }

    pub(super) fn stage_user(&mut self, item: &TranscriptItem, message: &Message) -> Result<()> {
        self.rows.push(Entry::item(self.items, item, &mut self.turns)?);
        self.items += 1;
        self.stage_message(message)
    }

    pub(super) fn stage_message(&mut self, message: &Message) -> Result<()> {
        self.rows.push(Entry {
            stream: "history",
            position: self.history,
            payload: serde_json::to_string(message)?,
            turn: None,
            checkpoint: None,
            run: None,
            search: None,
            files: Vec::new(),
        });
        self.history += 1;
        Ok(())
    }

    pub(super) fn changes_gallery(&self) -> bool {
        self.replace_from.is_some() || self.rows.iter().any(|row| !row.files.is_empty())
    }

    pub async fn write(&self, conn: &mut AnyConnection, owner: Uuid, id: Uuid) -> Result<()> {
        // Commit the grants with exactly the transcript snapshot that supplied them.
        if let Some((source, ids)) = &self.inherited {
            crate::attachments::Attachments::inherit(conn, owner, *source, id, ids).await?;
        }
        // Bound parameters per statement even when branching a long chat.
        let id = id.to_string();
        // Remove stale tool, checkpoint and turn indexes in the same transaction.
        if let Some(start) = self.replace_from {
            // Include the replacement prompt itself, not just the truncated tail.
            sqlx::query("DELETE FROM conversation_attachment_order WHERE owner_id=$1 AND conversation_id=$2 AND position >= $3")
                .bind(owner.to_string()).bind(&id).bind(start as i64).execute(&mut *conn).await?;
            sqlx::query("DELETE FROM conversation_entries WHERE conversation_id=$1 AND owner_id=$4 AND ((stream='history' AND position >= $2) OR (stream='items' AND position >= $3))")
                .bind(&id).bind(self.history as i64).bind(self.items as i64).bind(owner.to_string()).execute(&mut *conn).await?;
        }
        for batch in self.rows.chunks(112) {
            let mut sql = String::from(
                "INSERT INTO conversation_entries(conversation_id,owner_id,stream,position,payload,turn_number,checkpoint_offset,run_id,search_text) VALUES ",
            );
            for i in 0..batch.len() {
                if i != 0 {
                    sql.push(',');
                }
                let n = 7 * i + 3;
                sql.push_str(&format!(
                    "($1,$2,${n},${},${},${},${},${},${})",
                    n + 1,
                    n + 2,
                    n + 3,
                    n + 4,
                    n + 5,
                    n + 6
                ));
            }
            sql.push_str(
                " ON CONFLICT(conversation_id,stream,position) DO UPDATE SET payload=excluded.payload, checkpoint_offset=excluded.checkpoint_offset,run_id=excluded.run_id,turn_number=excluded.turn_number,search_text=excluded.search_text WHERE conversation_entries.owner_id=excluded.owner_id",
            );
            // Only generated numeric placeholders enter the SQL; all data is bound.
            let mut query = sqlx::query(sqlx::AssertSqlSafe(sql)).bind(&id).bind(owner.to_string());
            for row in batch {
                query = query
                    .bind(row.stream)
                    .bind(row.position as i64)
                    .bind(&row.payload)
                    .bind(row.turn)
                    .bind(row.checkpoint)
                    .bind(&row.run)
                    .bind(&row.search);
            }
            anyhow::ensure!(
                query.execute(&mut *conn).await?.rows_affected() == batch.len() as u64,
                "Conversation unavailable"
            );
        }
        // A live edit can displace a staged attachment while a save is in flight.
        for batch in self.edits.chunks(500) {
            let params = (3..batch.len() + 3).map(|n| format!("${n}")).collect::<Vec<_>>().join(",");
            let sql = format!(
                "DELETE FROM conversation_attachment_order WHERE owner_id=$1 AND conversation_id=$2 AND position IN ({params})"
            );
            let mut query = sqlx::query(sqlx::AssertSqlSafe(sql)).bind(owner.to_string()).bind(&id);
            for &position in batch {
                query = query.bind(position as i64);
            }
            query.execute(&mut *conn).await?;
        }
        let files = self
            .rows
            .iter()
            .flat_map(|row| row.files.iter().enumerate().map(move |(slot, file)| (row.position, slot, file)))
            .collect::<Vec<_>>();
        for batch in files.chunks(300) {
            let mut sql = String::from(
                "INSERT INTO conversation_attachment_order(owner_id,conversation_id,position,slot,file_id) VALUES ",
            );
            for i in 0..batch.len() {
                if i != 0 {
                    sql.push(',');
                }
                let n = 3 * i + 3;
                sql.push_str(&format!("($1,$2,${n},${},${})", n + 1, n + 2));
            }
            let mut query = sqlx::query(sqlx::AssertSqlSafe(sql)).bind(owner.to_string()).bind(&id);
            for &(position, slot, file) in batch {
                query = query.bind(position as i64).bind(slot as i64).bind(file.to_string());
            }
            query.execute(&mut *conn).await?;
        }
        Ok(())
    }
}

pub(super) async fn range<T: serde::de::DeserializeOwned>(
    conn: &mut AnyConnection,
    owner: Uuid,
    id: Uuid,
    stream: &str,
    start: usize,
    end: usize,
) -> Result<Vec<T>> {
    let mut rows = sqlx::query_scalar::<_,String>("SELECT payload FROM conversation_entries WHERE conversation_id=$1 AND owner_id=$5 AND stream=$2 AND position >= $3 AND position < $4 ORDER BY position")
        .bind(id.to_string()).bind(stream).bind(start as i64).bind(end as i64).bind(owner.to_string()).fetch(conn);
    let mut result = Vec::new();
    while let Some(data) = rows.try_next().await? {
        result.push(serde_json::from_str(&data)?);
    }
    anyhow::ensure!(result.len() == end - start, "incomplete conversation {stream}");
    Ok(result)
}

pub(super) async fn decode(
    conn: &mut AnyConnection,
    owner: Uuid,
    row: &AnyRow,
) -> Result<(Stored, Progress)> {
    let mut stored = stored_from(row)?;
    let mut progress = Progress::default();
    let history: i64 = row.try_get("history_count")?;
    let id = stored.summary.id;
    progress.history = history.try_into()?;
    progress.items = row.try_get::<i64, _>("item_count")?.try_into()?;
    // A detached run or its pending approval can predate the current page.
    let (start, turn) = if row.try_get::<i64, _>("running")? & 2 != 0 {
        (0, 0)
    } else {
        boundary(conn, owner, id, progress.items.saturating_sub(PAGE)).await?
    };
    progress.item_base = start;
    progress.turn_base = turn;
    if let Some(row)=sqlx::query("SELECT payload FROM conversation_entries WHERE conversation_id=$1 AND owner_id=$3 AND checkpoint_offset IS NOT NULL AND checkpoint_offset <= $2 ORDER BY position DESC LIMIT 1")
        .bind(id.to_string()).bind(history).bind(owner.to_string()).fetch_optional(&mut *conn).await? {
        let TranscriptItem::Compacted{checkpoint}=serde_json::from_str(&row.try_get::<String,_>("payload")?)? else {bail!("invalid checkpoint")};
        anyhow::ensure!(checkpoint.covered_until<=progress.history,"invalid checkpoint offset");
        progress.history_base=checkpoint.covered_until;
        progress.handoff=Some((checkpoint.covered_until,checkpoint.summary));
    }
    stored.history = range(conn, owner, id, "history", progress.history_base, progress.history).await?;
    stored.items = range(conn, owner, id, "items", start, progress.items).await?;
    progress.turns = turn + users(&stored.items);
    // A long suffix of unanswered prompts can push the latest answer off-page.
    let mut found = usage::restore(&mut progress.total, &stored.items);
    let mut end = start;
    while !found && end > 0 {
        let first = end.saturating_sub(PAGE);
        found = usage::restore(&mut progress.total, &range(conn, owner, id, "items", first, end).await?);
        end = first;
    }
    Ok((stored, progress))
}

fn bounds(len: usize, before: usize, limit: usize) -> std::ops::Range<usize> {
    let end = before.min(len);
    end.saturating_sub(limit)..end
}

impl Conversations {
    /// Absolute, exclusive cursor. Prefer live edits (including pending requests)
    /// without instantiating a runtime for a cold page.
    #[cfg(test)]
    pub async fn item_page(
        &self,
        id: Uuid,
        before: usize,
        limit: usize,
    ) -> Result<Option<(usize, Vec<TranscriptItem>)>> {
        let _slot = self.runtimes.lock(id).await;
        if let Some(c) = self.current(id)
            && c.with(|st| st.persisted.item_base == 0)
        {
            return Ok(Some(c.with(|st| {
                let window = bounds(st.stored.items.len(), before, limit);
                (window.start, st.stored.items[window].to_vec())
            })));
        }
        self.repository.items(id, false, before, limit).await
    }
}

impl ConversationRepository {
    pub(super) async fn items(
        &self,
        id: Uuid,
        archived: bool,
        before: usize,
        limit: usize,
    ) -> Result<Option<(usize, Vec<TranscriptItem>)>> {
        let mut tx = self.0.pool.begin().await?;
        let Some(count) = sqlx::query_scalar::<_, i64>("SELECT item_count FROM conversations WHERE id=$1 AND owner_id=$3 AND (($2=0 AND archived_at IS NULL) OR ($2<>0 AND archived_at IS NOT NULL))")
            .bind(id.to_string()).bind(i64::from(archived)).bind(self.0.owner.to_string()).fetch_optional(&mut *tx).await? else { return Ok(None) };
        let window = bounds(count.try_into()?, before, limit);
        let page = (window.start, range(&mut tx, self.0.owner, id, "items", window.start, window.end).await?);
        tx.commit().await?;
        Ok(Some(page))
    }
}

pub(crate) const PAGE: usize = 50;
pub(super) fn users(items: &[TranscriptItem]) -> usize {
    items.iter().filter(|i| matches!(i, TranscriptItem::User { .. })).count()
}
// Include the whole first turn: tool pairs and branch indices must not be split.
pub(super) fn start(items: &[TranscriptItem], limit: usize) -> usize {
    let target = items.len().saturating_sub(limit);
    items[..(target + 1).min(items.len())]
        .iter()
        .rposition(|i| matches!(i, TranscriptItem::User { .. }))
        .unwrap_or(0)
}
// Extra rows a bounded page may include to keep one file_send together.
const SEND_LOOKBACK: usize = 100;
/// Clients draw a send as one gallery and never merge rows across pages. Move
/// a page start inside such a run back to its call. Larger runs still split.
pub(super) fn send_start(items: &[TranscriptItem], index: usize) -> usize {
    let is_file = |i: usize| matches!(items.get(i), Some(TranscriptItem::AssistantAttachment { .. }));
    if !is_file(index) {
        return index;
    }
    let mut start = index;
    while start > 0 && is_file(start - 1) {
        start -= 1;
        if index - start >= SEND_LOOKBACK {
            return index;
        }
    }
    match start.checked_sub(1).map(|i| &items[i]) {
        Some(TranscriptItem::Tool { name, .. }) if name == "file_send" => start - 1,
        _ => start,
    }
}
fn foldable(item: &TranscriptItem) -> Option<(Uuid, bool)> {
    let TranscriptItem::Tool { id, name, ok: Some(ok), output, .. } = item else { return None };
    let result = output.as_deref().unwrap_or_default();
    if delegation_tool(name)
        || matches!(name.as_str(), "ask_user" | "request_credential" | "file_send" | "capsule_save")
        || result == "Cancelled by the user."
        || result.starts_with("The user denied")
        || result.starts_with("error: the user's policy")
    {
        return None;
    }
    Some((*id, !ok))
}

/// Newest first. A completed call may absorb older summaries, never a
/// trailing (possibly streaming) summary. Preserve singleton details.
#[derive(Default)]
struct DisplayPage {
    rows: Vec<TranscriptItem>,
    raw: usize,
    end: usize,
    run: Option<usize>,
}
impl DisplayPage {
    fn push(&mut self, pos: usize, item: &TranscriptItem, limit: usize) -> bool {
        use TranscriptItem::*;
        let tool = foldable(item);
        let summary = matches!(item, Summary { .. });
        let n = self.rows.len();
        if let Some(i) = self.run
            && (summary || tool.is_some())
        {
            match (&mut self.rows[i], tool) {
                (ToolGroup { id, start, count, tools, failed }, _) => {
                    *start = pos;
                    *count += 1;
                    if let Some((first, error)) = tool {
                        *id = first;
                        *tools += 1;
                        *failed += usize::from(error);
                    }
                }
                (Tool { ok, .. }, Some((id, error))) => {
                    let failed = usize::from(error) + usize::from(*ok == Some(false));
                    self.rows.truncate(i);
                    self.rows.push(ToolGroup { id, start: pos, count: n - i + 1, tools: 2, failed });
                }
                _ if n < limit + PAGE => self.rows.push(item.clone()),
                _ => return false,
            }
        } else {
            if n >= limit
                && !(n < limit + SEND_LOOKBACK
                    && matches!(self.rows.last(), Some(AssistantAttachment { .. }))
                    && (matches!(item, AssistantAttachment { .. })
                        || matches!(item, Tool { name, .. } if name == "file_send")))
            {
                return false;
            }
            self.run = tool.map(|_| n);
            self.rows.push(item.clone());
        }
        self.raw += 1;
        self.end = pos + self.raw;
        true
    }
    async fn prepend(
        &mut self,
        conn: &mut AnyConnection,
        owner: Uuid,
        id: Uuid,
        mut end: usize,
        limit: usize,
    ) -> Result<()> {
        // Scan the cold prefix backwards in bounded batches. Keep only
        // display rows, even when a run spans thousands of entries.

        'scan: while end > 0 {
            let first = end.saturating_sub(PAGE);
            let rows = range(conn, owner, id, "items", first, end).await?;
            for (pos, item) in (first..end).zip(rows.iter()).rev() {
                if !self.push(pos, item, limit) {
                    break 'scan;
                }
            }
            end = first;
        }
        Ok(())
    }
    fn finish(mut self, limit: usize) -> (usize, Vec<TranscriptItem>) {
        self.rows.reverse();
        let cut = send_start(&self.rows, self.rows.len().saturating_sub(limit));
        self.rows.drain(..cut);
        (self.end - self.raw + cut, self.rows)
    }
}

/// The resident suffix begins at a user row. Folding a long turn can
/// leave room for earlier turns even when the raw suffix exceeded PAGE.
pub(super) async fn fill_snapshot(c: &Conversation, snapshot: &mut Opened) -> Result<()> {
    let limit = PAGE.saturating_sub(snapshot.items.len());
    if limit == 0 || snapshot.item_start == 0 {
        return Ok(());
    }
    let mut page = DisplayPage::default();
    let mut conn = c.db.pool.acquire().await?;
    page.prepend(&mut conn, c.db.owner, c.id, snapshot.item_start, limit).await?;
    let (start, mut items) = page.finish(limit);
    snapshot.item_start = start;
    snapshot.turn_start -= users(&items);
    items.append(&mut snapshot.items);
    snapshot.items = items;
    Ok(())
}

pub(crate) fn lazy_tail(items: &[TranscriptItem], base: usize, limit: usize) -> (usize, Vec<TranscriptItem>) {
    let mut page = DisplayPage::default();
    for (pos, item) in items.iter().enumerate().rev() {
        if !page.push(base + pos, item, limit) {
            break;
        }
    }
    let (start, items) = page.finish(limit);
    (start.saturating_sub(base), items)
}

async fn boundary(conn: &mut AnyConnection, owner: Uuid, id: Uuid, target: usize) -> Result<(usize, usize)> {
    let row=sqlx::query("SELECT position,turn_number FROM conversation_entries WHERE conversation_id=$1 AND owner_id=$3 AND turn_number IS NOT NULL AND position<=$2 ORDER BY position DESC LIMIT 1")
        .bind(id.to_string()).bind(target as i64).bind(owner.to_string()).fetch_optional(conn).await?;
    match row {
        Some(row) => Ok((
            row.try_get::<i64, _>("position")?.try_into()?,
            row.try_get::<i64, _>("turn_number")?.try_into()?,
        )),
        None => Ok((0, 0)),
    }
}

impl Conversations {
    pub async fn transcript(
        &self,
        id: Uuid,
        before: usize,
        limit: usize,
    ) -> Result<Option<unum_proto::client::TranscriptPage>> {
        self.transcript_window(id, false, Some(before), limit, Window::Turns).await
    }

    pub(crate) async fn transcript_window(
        &self,
        id: Uuid,
        archived: bool,
        before: Option<usize>,
        limit: usize,
        window: Window,
    ) -> Result<Option<unum_proto::client::TranscriptPage>> {
        use unum_proto::client::TranscriptPage;
        let bounded = window != Window::Turns;
        let limit = if bounded { limit.min(PAGE) } else { limit };
        let _slot = self.runtimes.lock(id).await;
        // The live page may include unsaved calls or updates. Hold admission
        // through any prefix read so a regeneration cannot splice two versions.
        let live = if bounded && !archived { self.current(id) } else { None };
        let mut suffix = Vec::new();
        let mut display = DisplayPage::default();
        let _save = if let Some(c) = &live {
            let guard = c.save.lock().await;
            if let Some(end) = before {
                let page = c.with(|st| {
                    let base = st.persisted.item_base;
                    let local_end = end.saturating_sub(base);
                    if st.deleted || local_end > st.stored.items.len() {
                        return None;
                    }
                    // The live range begins at a prompt, so no send crosses it.
                    if window == Window::Lazy {
                        let mut pos = local_end;
                        while pos > 0 && display.push(base + pos - 1, &st.stored.items[pos - 1], limit) {
                            pos -= 1;
                        }
                        return Some((
                            pos > 0,
                            base + pos,
                            st.persisted.turn_base + users(&st.stored.items[..pos]),
                        ));
                    }
                    let local_start = send_start(&st.stored.items, local_end.saturating_sub(limit));
                    suffix.extend_from_slice(&st.stored.items[local_start..local_end]);
                    let turn_start = st.persisted.turn_base + users(&st.stored.items[..local_start]);
                    Some((end.saturating_sub(limit) >= base, base + local_start, turn_start))
                });
                let Some((complete, item_start, turn_start)) = page else { return Ok(None) };
                if complete && window == Window::Lazy {
                    let (start, items) = display.finish(limit);
                    return Ok(Some(TranscriptPage { item_start: start, turn_start, items }));
                }
                if complete {
                    return Ok(Some(TranscriptPage { item_start, turn_start, items: suffix }));
                }
            }
            Some(guard)
        } else {
            None
        };
        let mut tx = self.db.pool.begin().await?;
        let Some(len) = sqlx::query_scalar::<_, i64>(
            "SELECT item_count FROM conversations WHERE id=$1 AND owner_id=$2 \
             AND (($3=0 AND archived_at IS NULL) OR ($3<>0 AND archived_at IS NOT NULL))",
        )
        .bind(id.to_string())
        .bind(self.db.owner.to_string())
        .bind(i64::from(archived))
        .fetch_optional(&mut *tx)
        .await?
        else {
            return Ok(None);
        };
        let len = usize::try_from(len)?;
        let before = before.unwrap_or(len);
        let persisted_end = before - suffix.len() - display.raw;
        if persisted_end > len {
            return Ok(None);
        }
        let target = before.saturating_sub(limit);
        let (item_start, turn_start) = if bounded {
            let mut target = target;
            if window == Window::Lazy {
                display.prepend(&mut tx, self.db.owner, id, persisted_end, limit).await?;
                (target, suffix) = display.finish(limit);
            } else if target > 0 && target < persisted_end {
                let at =
                    range::<TranscriptItem>(&mut tx, self.db.owner, id, "items", target, target + 1).await?;
                if matches!(at[0], TranscriptItem::AssistantAttachment { .. }) {
                    let first = target.saturating_sub(SEND_LOOKBACK);
                    let rows = range(&mut tx, self.db.owner, id, "items", first, target + 1).await?;
                    target = first + send_start(&rows, target - first);
                }
            }
            // User rows carry zero-based turn numbers. Count only those strictly
            // before target, including the user of a partially visible turn.
            let previous = sqlx::query_scalar::<_, i64>(
                "SELECT turn_number FROM conversation_entries WHERE conversation_id=$1 AND owner_id=$2 AND turn_number IS NOT NULL AND position<$3 ORDER BY position DESC LIMIT 1",
            ).bind(id.to_string()).bind(self.db.owner.to_string()).bind(target as i64).fetch_optional(&mut *tx).await?;
            (target, usize::try_from(previous.unwrap_or(-1) + 1)?)
        } else {
            boundary(&mut tx, self.db.owner, id, target).await?
        };
        let items = if window == Window::Lazy {
            suffix
        } else {
            let mut items = range(&mut tx, self.db.owner, id, "items", item_start, persisted_end).await?;
            items.append(&mut suffix);
            items
        };
        let page = TranscriptPage { item_start, turn_start, items };
        tx.commit().await?;
        Ok(Some(page))
    }
}

impl State {
    // Only trim fully committed, idle prefixes. In-flight indexes never move.
    pub(super) fn release_prefix(&mut self) {
        if self.deleted
            || !self.background.is_empty()
            || self.activity.is_some()
            || !self.persisted.dirty.is_empty()
            || self.persisted.items != self.persisted.item_base + self.stored.items.len()
            || self.persisted.history != self.persisted.history_base + self.stored.history.len()
        {
            return;
        }
        let (offset, summary) = self.handoff();
        if offset > self.persisted.history_base {
            self.stored.history.drain(..offset - self.persisted.history_base);
            self.persisted.history_base = offset;
            self.costs = Default::default();
        }
        if offset > 0 {
            self.persisted.handoff = Some((offset, summary));
        }
        if self.stored.items.len() > 2 * PAGE {
            let cut = start(&self.stored.items, PAGE);
            self.persisted.turn_base += users(&self.stored.items[..cut]);
            self.persisted.item_base += cut;
            self.stored.items.drain(..cut);
        }
    }
}
#[cfg(test)]
mod tests {
    use super::*;
    use unum_proto::subagents::{Status, Task};

    fn request(id: Uuid) -> TranscriptItem {
        TranscriptItem::Request {
            id,
            request: RequestKind::Choice { question: "pick".into(), options: vec!["one".into()] },
            state: RequestState::Pending,
        }
    }

    fn run(id: Uuid) -> Run {
        Run {
            id,
            batch: Uuid::new_v4(),
            agent_id: None,
            task: Task { agent: "Unum".into(), title: "test".into(), task: "test".into() },
            model: "mock".into(),
            status: Status::Running,
            steps: 0,
            usage: Default::default(),
            started_at: 1,
            finished_at: None,
            response: String::new(),
            result: None,
            activity: vec![],
        }
    }

    fn call(name: &str, ok: Option<bool>, output: &str) -> TranscriptItem {
        TranscriptItem::Tool {
            id: Uuid::new_v4(),
            name: name.into(),
            arguments: serde_json::json!({"private":true}),
            ok,
            output: Some(output.into()),
            started_at: None,
        }
    }

    #[test]
    fn lazy_keeps_live_and_special_rows_addressable() {
        let done = call("test", Some(true), "detail");
        for separate in [
            call("test", None, ""),
            call("test", Some(false), "Cancelled by the user."),
            call("test", Some(false), "The user denied access"),
            call("test", Some(false), "error: the user's policy blocked it"),
            call("file_send", Some(true), ""),
            call("capsule_save", Some(true), ""),
            call("ask_user", Some(true), ""),
            call("request_credential", Some(true), ""),
            call("subagent_spawn", Some(true), ""),
            TranscriptItem::Thought { seconds: 1 },
            request(Uuid::new_v4()),
        ] {
            let rows = [done.clone(), separate, done.clone()];
            assert_eq!(lazy_tail(&rows, 33, PAGE).1.len(), 3);
        }
        let rows =
            [done.clone(), done, TranscriptItem::Summary { id: Uuid::new_v4(), text: "streaming".into() }];
        assert!(matches!(
            &lazy_tail(&rows, 33, 2).1[..],
            [TranscriptItem::ToolGroup { start: 33, count: 2, .. }, TranscriptItem::Summary { .. }]
        ));
    }

    #[tokio::test]
    async fn lazy_summary_and_detail_use_raw_positions_live_and_archived() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = chats.create("lazy", None).await?;
        let id = c.id;
        let mut rows =
            vec![TranscriptItem::User { text: "question".into(), attachments: vec![], route: None }];
        for n in 0..512 {
            rows.push(TranscriptItem::Summary { id: Uuid::new_v4(), text: "reasoning".into() });
            rows.push(call("test", Some(n != 7), "detail"));
        }
        rows.push(TranscriptItem::Assistant { text: "reply".into(), usage_calls: vec![], usage_total: None });
        c.with(|st| {
            st.stored.history.push(Message::user("question"));
            st.stored.items = rows.clone();
        });
        c.finish(None).await?;
        let opened = c.open_socket(Window::Lazy).await?;
        assert_eq!((opened.item_start, opened.turn_start, opened.items.len()), (0, 0, 3));
        let group = serde_json::to_value(&opened.items[1])?;
        assert_eq!(
            group,
            serde_json::json!({"type":"tool_group","id":serde_json::to_value(&rows[2])?["id"],"start":1,"count":1024,"tools":512,"failed":1})
        );
        assert_eq!(c.open_socket(Window::Bounded).await?.items.len(), PAGE);
        for archived in [false, true] {
            if archived {
                assert!(chats.archive(id).await?);
            }
            let page = chats
                .transcript_window(id, archived, (!archived).then_some(rows.len()), 2, Window::Lazy)
                .await?
                .unwrap();
            assert_eq!((page.item_start, page.turn_start, page.items.len()), (1, 1, 2));
            assert_eq!(serde_json::to_value(&page.items[0])?, group);
            let mut end = 1025;
            while end > 1 {
                let limit = 20.min(end - 1);
                let detail =
                    chats.transcript_window(id, archived, Some(end), limit, Window::Bounded).await?.unwrap();
                assert_eq!((detail.item_start, detail.turn_start), (end - limit, 1));
                assert_eq!(
                    serde_json::to_value(&detail.items)?,
                    serde_json::to_value(&rows[end - limit..end])?
                );
                end = detail.item_start;
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn lazy_open_fills_from_prior_persisted_turns() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = chats.create("lazy", None).await?;
        c.with(|st| {
            for _ in 0..20 {
                st.stored.history.push(Message::user("question"));
                st.stored.items.push(TranscriptItem::User {
                    text: "question".into(),
                    attachments: vec![],
                    route: None,
                });
                st.stored.items.extend((0..60).map(|_| call("test", Some(true), "detail")));
                st.stored.items.push(TranscriptItem::Assistant {
                    text: "reply".into(),
                    usage_calls: vec![],
                    usage_total: None,
                });
            }
        });
        c.finish(None).await?;
        let opened = c.open_socket(Window::Lazy).await?;
        assert_eq!((opened.item_start, opened.turn_start, opened.items.len()), (3 * 62 + 1, 4, PAGE));
        let page = chats.transcript_window(c.id, false, Some(20 * 62), PAGE, Window::Lazy).await?.unwrap();
        assert_eq!((page.item_start, page.turn_start), (opened.item_start, opened.turn_start));
        assert_eq!(serde_json::to_value(page.items)?, serde_json::to_value(opened.items)?);
        Ok(())
    }

    #[tokio::test]
    async fn bounded_single_turn_round_trips_live_and_archived_pages() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        for count in [1_284, 10_000] {
            let c = chats.create("long turn", None).await?;
            c.with(|st| {
                st.stored.history.push(Message::user("question"));
                st.stored.items.push(TranscriptItem::User {
                    text: "question".into(),
                    attachments: vec![],
                    route: Some(TurnModel {
                        agent_id: None,
                        provider: Uuid::nil(),
                        model: "mock".into(),
                        context_window: None,
                        effort: None,
                    }),
                });
                st.stored.items.extend((1..count).map(|i| TranscriptItem::Thought { seconds: i as u64 }));
            });
            c.finish(None).await?;
            let id = c.id;
            drop(c);
            let c = chats.get(id).await?.unwrap();
            assert_eq!(c.open_socket(Window::Turns).await?.items.len(), count);
            let opened = c.open_socket(Window::Bounded).await?;
            assert_eq!(opened.latest_route.unwrap().model, "mock");
            assert_eq!((opened.item_start, opened.turn_start, opened.items.len()), (count - PAGE, 1, PAGE));
            assert_eq!(chats.transcript(id, count - PAGE, PAGE).await?.unwrap().item_start, 0);
            for archived in [false, true] {
                if archived {
                    assert!(chats.archive(id).await?);
                }
                let mut end = if archived { count } else { opened.item_start };
                while end > 0 {
                    let cursor = (end != count).then_some(end);
                    let page =
                        chats.transcript_window(id, archived, cursor, 200, Window::Bounded).await?.unwrap();
                    assert_eq!(page.items.len(), end.min(PAGE));
                    assert_eq!(page.item_start + page.items.len(), end);
                    assert_eq!(page.turn_start, usize::from(page.item_start != 0));
                    for (pos, item) in (page.item_start..end).zip(page.items) {
                        match item {
                            TranscriptItem::User { .. } => assert_eq!(pos, 0),
                            TranscriptItem::Thought { seconds } => assert_eq!(seconds as usize, pos),
                            _ => panic!("unexpected item"),
                        }
                    }
                    end = page.item_start;
                }
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn bounded_pages_never_start_inside_a_file_send() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let user = || TranscriptItem::User { text: "q".into(), attachments: vec![], route: None };
        // 99 files plus their call fit the lookback; 130 files do not.
        for (size, whole) in [(1, true), (30, true), (99, true), (130, false)] {
            for tail in [0, 10, 49, 50] {
                let c = chats.create("files", None).await?;
                let id = c.id;
                let file = Uuid::new_v4();
                sqlx::query("INSERT INTO attachments(id,conversation_id,name,mime,size,created_at,owner_id) VALUES($1,$2,'f','text/plain',1,1,$3)")
                    .bind(file.to_string()).bind(id.to_string()).bind(db.owner.to_string()).execute(&db.pool).await?;
                let mut items = vec![];
                for _ in 0..2 {
                    items.push(user());
                    items.extend((0..60).map(|i| TranscriptItem::Thought { seconds: i }));
                    items.push(TranscriptItem::Tool {
                        id: Uuid::new_v4(),
                        name: "file_send".into(),
                        arguments: serde_json::json!({}),
                        ok: Some(true),
                        output: Some("sent".into()),
                        started_at: None,
                    });
                    items.extend((0..size).map(|i| TranscriptItem::AssistantAttachment {
                        file: unum_proto::client::Attachment {
                            id: file,
                            name: format!("{i}.txt"),
                            mime: "text/plain".into(),
                            size: 1,
                            metadata: Default::default(),
                        },
                    }));
                    items.extend((0..tail).map(|i| TranscriptItem::Thought { seconds: i }));
                }
                c.with(|st| {
                    st.stored.history.push(Message::user("q"));
                    st.stored.items = items.clone();
                });
                c.finish(None).await?;
                drop(c);
                let c = chats.get(id).await?.unwrap();
                // The second turn is live, the first is read from the database.
                assert_eq!(c.with(|st| st.persisted.item_base), items.len() / 2);
                let opened = c.open_socket(Window::Bounded).await?;
                for archived in [false, true] {
                    let (mut end, mut seen) = (items.len(), vec![]);
                    if archived {
                        assert!(chats.archive(id).await?);
                    } else {
                        end = opened.item_start;
                        seen = opened.items.clone();
                        assert_eq!(opened.turn_start, users(&items[..end]));
                        assert!(!whole || !matches!(seen[0], TranscriptItem::AssistantAttachment { .. }));
                    }
                    while end > 0 {
                        let cursor = (end != items.len()).then_some(end);
                        let mut page = chats
                            .transcript_window(id, archived, cursor, PAGE, Window::Bounded)
                            .await?
                            .unwrap();
                        let split = matches!(page.items[0], TranscriptItem::AssistantAttachment { .. });
                        assert!(!whole || !split, "{size} files, tail {tail}, archived {archived}");
                        assert_eq!(page.item_start + page.items.len(), end);
                        assert!(page.items.len() <= PAGE + 100);
                        assert_eq!(page.turn_start, users(&items[..page.item_start]));
                        end = page.item_start;
                        page.items.append(&mut seen);
                        seen = page.items;
                    }
                    assert_eq!(serde_json::to_value(&seen)?, serde_json::to_value(&items)?);
                }
            }
        }
        Ok(())
    }

    #[tokio::test]
    async fn bounded_live_controls_and_partial_text_do_not_shift_rows() -> Result<()> {
        let chats = Conversations::load(Db::connect(&unum_test_db::fresh().await?).await?).await?;
        let c = chats.create("live", None).await?;
        let worker = Uuid::new_v4();
        let tool = Uuid::new_v4();
        c.with(|st| {
            st.background.insert(worker, watch::channel(false).0);
            st.stored.items.push(TranscriptItem::Subagent { run: run(worker) });
            st.stored.items.push(request(Uuid::new_v4()));
            st.stored.items.push(TranscriptItem::Tool {
                id: tool,
                name: "subagent_run".into(),
                arguments: serde_json::json!({}),
                ok: None,
                output: None,
                started_at: None,
            });
            st.stored.items.extend((0..PAGE).map(|_| TranscriptItem::Thought { seconds: 1 }));
            st.partial = Some("stream".into());
        });
        let opened = c.open_socket(Window::Bounded).await?;
        assert_eq!((opened.item_start, opened.turn_start, opened.items.len()), (4, 0, PAGE));
        assert!(matches!(opened.items.last(), Some(TranscriptItem::Assistant {text, ..}) if text=="stream"));
        assert_eq!(opened.pending_requests.len(), 1);
        assert_eq!(opened.active_runs[0].id, worker);
        assert_eq!(opened.pending_delegations, [tool]);
        assert_eq!(c.open_socket(Window::Turns).await?.items.len(), PAGE + 4);
        c.finish_activity(tool, None, true, "done".into());
        c.update_run(worker, false, |r| r.steps = 7);
        let page = chats
            .transcript_window(c.id, false, Some(opened.item_start), PAGE, Window::Bounded)
            .await?
            .unwrap();
        assert_eq!(page.items.len(), 4);
        assert!(matches!(&page.items[0], TranscriptItem::Subagent {run} if run.steps==7));
        assert!(matches!(&page.items[2], TranscriptItem::Tool { ok: Some(true), .. }));
        Ok(())
    }

    #[tokio::test]
    async fn usage_crosses_cold_prefix_checkpoint_and_fork_but_not_future_answers() -> Result<()> {
        use crate::turn_log::{record_usage, scope};
        use unum_proto::client::UsageCall;
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("usage", None).await?;
        let id = c.id;
        let call = UsageCall {
            model: "a".into(),
            input: Some(20),
            output: Some(7),
            cache_read: Some(8),
            ..Default::default()
        };
        let question = |st: &mut State| {
            st.stored.history.push(Message::user("question"));
            st.stored.items.push(TranscriptItem::User {
                text: "question".into(),
                attachments: vec![],
                route: None,
            });
        };
        c.with(question);
        scope(id, Uuid::new_v4(), "user", async {
            record_usage(call.clone());
            c.commit_reply(&Message::assistant("first")).await
        })
        .await?;
        assert!(!c.with(|st| st.persisted.total.partial));
        c.with(|st| {
            st.stored.items.push(checkpoint(2));
            for _ in 0..(2 * PAGE) {
                question(st);
            }
        });
        c.on_text("interrupted");
        c.commit_partial().await;
        c.finish(None).await?;
        drop(c);
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.get(id).await?.unwrap();
        assert!(c.with(|st| st.persisted.item_base > 2));
        assert_eq!(c.active_history().1, "checkpoint");
        scope(id, Uuid::new_v4(), "user", async {
            record_usage(call.clone());
            record_usage(UsageCall { input: Some(10), output: Some(1), ..Default::default() });
            c.commit_reply(&Message::assistant("continued")).await
        })
        .await?;
        let total = c.with(|st| st.persisted.total.clone());
        assert_eq!((total.responses, total.input, total.output), (2, Some(50), Some(15)));
        assert_eq!((total.paired_input, total.paired_read), (40, 16));
        assert!(total.partial);
        let files = crate::attachments::Attachments::new(db, Arc::new(object_store::memory::InMemory::new()));
        let request = serde_json::from_value(serde_json::json!({"turn":0,"regenerate":false}))?;
        let fork = chats.branch(&c, &request, &files).await?;
        let inherited = fork.with(|st| st.persisted.total.clone());
        assert_eq!((inherited.responses, inherited.input, inherited.partial), (1, Some(20), false));
        scope(fork.id, Uuid::new_v4(), "user", async {
            record_usage(call);
            fork.commit_reply(&Message::assistant("different")).await
        })
        .await?;
        assert_eq!(fork.with(|st| st.persisted.total.input), Some(40));
        assert_eq!(c.with(|st| st.persisted.total.clone()), total);
        Ok(())
    }

    #[tokio::test]
    async fn paged_reload_checkpoint_offsets_and_legacy_socket() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("paged", None).await?;
        let id = c.id;
        c.with(|st| {
            for i in 0..120 {
                let text = format!("question {i}");
                st.stored.history.push(Message::user(text.clone()));
                st.stored.items.push(TranscriptItem::User { text, attachments: vec![], route: None });
                st.stored.items.push(TranscriptItem::Assistant {
                    text: "answer".into(),
                    usage_calls: vec![],
                    usage_total: None,
                });
                if i == 60 {
                    st.stored.items.push(checkpoint(60));
                }
            }
        });
        c.finish(None).await?;
        assert_eq!(c.with(|s| s.stored.items.len()), 50);
        let original = c.open_socket(Window::Full).await?.items;
        drop(c);
        let c = chats.get(id).await?.unwrap();
        assert_eq!(c.with(|s| s.stored.history.len()), 60);
        assert_eq!(c.active_history().1, "checkpoint");
        // Straddle the cold/live join, cutting between question and answer.
        let joined = chats.transcript_window(id, false, Some(194), 4, Window::Bounded).await?.unwrap();
        assert_eq!((joined.item_start, joined.turn_start), (190, 95));
        assert_eq!(serde_json::to_value(joined.items)?, serde_json::to_value(&original[190..194])?);
        let mut tail = c.open_socket(Window::Turns).await?;
        assert_eq!((tail.item_start, tail.turn_start, tail.items.len()), (191, 95, 50));
        while tail.item_start > 0 {
            let mut page = chats.transcript(id, tail.item_start, 50).await?.unwrap();
            assert_eq!(page.turn_start + users(&page.items), tail.turn_start);
            assert_eq!(page.item_start + page.items.len(), tail.item_start);
            tail.item_start = page.item_start;
            tail.turn_start = page.turn_start;
            page.items.append(&mut tail.items);
            tail.items = page.items;
        }
        assert_eq!(serde_json::to_value(tail.items)?, serde_json::to_value(original)?);
        c.commit_reply(&Message::assistant("continued")).await?;
        drop(c);
        let c = chats.get(id).await?.unwrap();
        assert_eq!(c.active_history().2.len(), 61);
        assert_eq!(c.open_socket(Window::Full).await?.items.len(), 242);
        Ok(())
    }

    fn checkpoint(covered_until: usize) -> TranscriptItem {
        TranscriptItem::Compacted {
            checkpoint: unum_proto::client::Checkpoint {
                covered_until,
                summary: "checkpoint".into(),
                model: "test".into(),
                before: 1,
                after: 1,
                created_at: 1,
                trigger: "manual".into(),
            },
        }
    }

    async fn rows(
        db: &Db,
        id: Uuid,
    ) -> Result<Vec<(String, i64, String, Option<i64>, Option<i64>, Option<String>)>> {
        let rows = sqlx::query(
            "SELECT stream,position,payload,turn_number,checkpoint_offset,run_id FROM conversation_entries \
             WHERE conversation_id=$1 ORDER BY stream,position",
        )
        .bind(id.to_string())
        .fetch_all(&db.pool)
        .await?;
        rows.iter()
            .map(|r| {
                Ok((
                    r.try_get("stream")?,
                    r.try_get("position")?,
                    r.try_get("payload")?,
                    r.try_get("turn_number")?,
                    r.try_get("checkpoint_offset")?,
                    r.try_get("run_id")?,
                ))
            })
            .collect()
    }

    #[tokio::test]
    async fn migration_moves_json_arrays_into_indexed_entries() -> Result<()> {
        check_entries_upgrade(&unum_test_db::fresh().await?).await
    }

    #[tokio::test]
    #[ignore = "requires an empty disposable PostgreSQL database (run scripts/test-migrations)"]
    async fn postgres_entries_upgrade() -> Result<()> {
        check_entries_upgrade(&std::env::var("UNUM_TEST_POSTGRES_URL")?).await
    }

    async fn check_entries_upgrade(url: &str) -> Result<()> {
        let db = Db::connect_until(url, 32).await?;
        let special = "한글 日本語 🦀\n\t\0 vs \\u0000";
        let mut items = vec![TranscriptItem::Tool {
            id: Uuid::new_v4(),
            name: "read".into(),
            arguments: serde_json::json!({"nested": [special]}),
            ok: Some(true),
            output: Some(special.into()),
            started_at: None,
        }];
        let file = |name: &str| unum_proto::client::Attachment {
            id: Uuid::new_v4(),
            name: name.to_owned(),
            mime: "text/plain".into(),
            size: 1,
            metadata: Default::default(),
        };
        let (a, b, sent) = (file("a"), file("b"), file("c"));
        items.push(TranscriptItem::User {
            text: "ordered files".into(),
            route: None,
            attachments: vec![b.clone(), a.clone()],
        });
        items.push(TranscriptItem::AssistantAttachment { file: sent.clone() });
        items.push(TranscriptItem::AssistantAttachment { file: b.clone() });
        for i in 0..201 {
            items.push(TranscriptItem::User { text: format!("q{i}"), attachments: vec![], route: None });
            items.push(TranscriptItem::Thought { seconds: i });
            if i == 150 {
                items.push(checkpoint(3));
                items.push(TranscriptItem::Subagent { run: run(Uuid::new_v4()) });
            }
        }
        let history =
            vec![Message::user(special), Message::assistant("a"), Message::user("b"), Message::user("c")];
        let (legacy, empty, current) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        for (id, history, items) in [
            (legacy, serde_json::to_string(&history)?, serde_json::to_string(&items)?),
            (empty, "[]".into(), "[]".into()),
        ] {
            sqlx::query("INSERT INTO conversations(id,title,created_at,updated_at,history,items) VALUES ($1,'legacy',1,1,$2,$3)")
                .bind(id.to_string()).bind(history).bind(items).execute(&db.pool).await?;
        }
        for file in [&a, &b, &sent] {
            sqlx::query("INSERT INTO attachments(id,conversation_id,name,mime,size,created_at) VALUES($1,$2,$3,'text/plain',1,1)")
                .bind(file.id.to_string()).bind(legacy.to_string()).bind(&file.name).execute(&db.pool).await?;
        }
        // Rows already in entry form keep their counts and entries.
        sqlx::query("INSERT INTO conversations(id,title,created_at,updated_at,history,items,history_count,item_count) VALUES ($1,'current',1,1,'[]','[]',0,1)")
            .bind(current.to_string()).execute(&db.pool).await?;
        sqlx::query(r#"INSERT INTO conversation_entries(conversation_id,stream,position,payload,turn_number) VALUES ($1,'items',0,'{"type":"user","text":"kept"}',0)"#)
            .bind(current.to_string()).execute(&db.pool).await?;
        db.migrate().await?;
        let migrated = rows(&db, legacy).await?;
        db.migrate().await?;
        assert_eq!(rows(&db, legacy).await?, migrated);

        // The same items written by the current save path produce identical rows.
        let chats = Conversations::load(db.clone()).await?;
        let reference = chats.create("reference", None).await?;
        reference.with(|st| {
            st.stored.history = history.clone();
            st.stored.items = items.clone();
        });
        reference.persist().await?;
        assert_eq!(rows(&db, legacy).await?, rows(&db, reference.id).await?);
        assert_eq!(rows(&db, empty).await?, vec![]);
        assert_eq!(rows(&db, current).await?.len(), 1);
        let counts = sqlx::query("SELECT history_count,item_count FROM conversations WHERE id=$1")
            .bind(legacy.to_string())
            .fetch_one(&db.pool)
            .await?;
        assert_eq!((counts.try_get::<i64, _>(0)?, counts.try_get::<i64, _>(1)?), (4, items.len() as i64));
        assert!(sqlx::query("INSERT INTO conversations(id,title,created_at,updated_at,item_count) VALUES ('x','x',1,1,NULL)").execute(&db.pool).await.is_err());
        assert!(sqlx::query("SELECT items FROM conversations").execute(&db.pool).await.is_err());

        let c = chats.get(legacy).await?.unwrap();
        assert_eq!(c.active_history().1, "checkpoint");
        assert_eq!(c.active_history().2.len(), 1);
        assert_eq!(chats.get(empty).await?.unwrap().open().items.len(), 0);
        let mut tail = c.open_socket(Window::Turns).await?;
        while tail.item_start > 0 {
            let mut page = chats.transcript(legacy, tail.item_start, 50).await?.unwrap();
            assert_eq!(page.turn_start + users(&page.items), tail.turn_start);
            tail.item_start = page.item_start;
            tail.turn_start = page.turn_start;
            page.items.append(&mut tail.items);
            tail.items = page.items;
        }
        assert_eq!(serde_json::to_value(tail.items)?, serde_json::to_value(&items)?);
        drop(c);
        assert!(chats.archive(legacy).await?);
        assert_eq!(
            serde_json::to_value(chats.archived_items(legacy).await?.unwrap())?,
            serde_json::to_value(&items)?
        );
        assert!(chats.restore(legacy).await?);
        // Corrupt an unrelated position: a cold page must not decode the prefix.
        sqlx::query("UPDATE conversation_entries SET payload='bad' WHERE stream='items' AND position=0")
            .execute(&db.pool)
            .await?;
        // Neither a repeat migration nor a gallery read should parse even the
        // attachment-bearing positions. Identical references are not grants.
        sqlx::query(
            "UPDATE conversation_entries SET payload='bad' WHERE stream='items' AND position IN (1,2,3)",
        )
        .execute(&db.pool)
        .await?;
        db.migrate().await?;
        let files =
            crate::attachments::Attachments::new(db.clone(), Arc::new(object_store::memory::InMemory::new()));
        assert_eq!(files.gallery(legacy).await?, vec![b, a, sent]);
        assert!(files.gallery(reference.id).await?.is_empty());
        assert!(files.scoped(Uuid::new_v4()).gallery(legacy).await?.is_empty());
        let (start, page) = chats.item_page(legacy, usize::MAX, 2).await?.unwrap();
        assert_eq!(start, items.len() - 2);
        assert_eq!(serde_json::to_value(page)?, serde_json::to_value(&items[items.len() - 2..])?);
        assert!(chats.item_page(legacy, 0, 5).await?.unwrap().1.is_empty());
        assert!(chats.delete(legacy).await?);
        assert!(chats.item_page(legacy, 1, 1).await?.is_none());
        assert!(rows(&db, legacy).await?.is_empty());
        assert!(files.gallery(legacy).await?.is_empty());
        Ok(())
    }

    #[tokio::test]
    async fn retry_writes_only_dirty_versions_and_appends() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        let (tool, req, worker, summary) = (Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4(), Uuid::new_v4());
        c.with(|st| {
            st.stored.history.push(Message::user("unchanged"));
            st.stored.items.push(TranscriptItem::Thought { seconds: 1 });
        });
        c.tool_started(tool, "test", &serde_json::json!({}));
        c.with(|st| st.stored.items.push(request(req)));
        c.register_runs(vec![run(worker)]);
        c.summary_delta(summary, "a");
        c.persist().await?;
        sqlx::query(
            "CREATE TRIGGER immutable_prefix BEFORE INSERT ON conversation_entries
             FOR EACH ROW WHEN (NEW.position = 0) EXECUTE FUNCTION public.unum_test_fail('prefix rewritten')",
        )
        .execute(&db.pool)
        .await?;
        c.update_run(worker, true, |r| r.response.push('a'));
        let snapshot = c.with(|st| st.persisted.snapshot(&st.stored, &[]))?;
        assert_eq!(snapshot.rows.len(), 1);
        c.update_run(worker, false, |r| {
            r.response.push('b');
            r.status = Status::Completed;
        });
        c.with(|st| st.persisted.committed(&snapshot));
        c.finish_activity(tool, None, true, "done".into());
        c.summary_delta(summary, "b");
        c.with(|st| {
            assert!(Conversation::set_request_state(st, req, RequestState::Denied));
            st.stored.items.push(TranscriptItem::Thought { seconds: 2 });
            st.stored.history.push(Message::assistant("new"));
        });
        sqlx::query(
            "CREATE TRIGGER fail_tail BEFORE INSERT ON conversation_entries
             FOR EACH ROW WHEN (NEW.position = 5) EXECUTE FUNCTION public.unum_test_fail('tail')",
        )
        .execute(&db.pool)
        .await?;
        assert!(c.persist().await.is_err());
        assert_eq!(
            sqlx::query_scalar::<_, i64>("SELECT item_count FROM conversations WHERE id=$1")
                .bind(c.id.to_string())
                .fetch_one(&db.pool)
                .await?,
            5
        );
        sqlx::query("DROP TRIGGER fail_tail ON conversation_entries").execute(&db.pool).await?;
        c.persist().await?;
        assert!(c.with(|st| st.persisted.snapshot(&st.stored, &[]))?.rows.is_empty());
        let fresh = Conversations::load(db).await?.get(c.id).await?.unwrap();
        assert_eq!(serde_json::to_string(&fresh.open().items)?, serde_json::to_string(&c.open().items)?);
        assert_eq!(fresh.active_history().2.len(), 2);
        Ok(())
    }

    #[tokio::test]
    async fn interrupted_old_entries_are_repaired_once() -> Result<()> {
        let db = Db::connect(&unum_test_db::fresh().await?).await?;
        let chats = Conversations::load(db.clone()).await?;
        let c = chats.create("test", None).await?;
        c.register_runs(vec![run(Uuid::new_v4())]);
        c.with(|st| st.stored.items.push(request(Uuid::new_v4())));
        c.tool_started(Uuid::new_v4(), "subagent_run", &serde_json::json!({}));
        c.persist().await?;
        for _ in 0..2 {
            let fresh = Conversations::load(db.clone()).await?.get(c.id).await?.unwrap();
            let items = fresh.open().items;
            assert_eq!(items.len(), 4);
            assert!(matches!(&items[0],TranscriptItem::Subagent{run} if run.status==Status::Interrupted));
            assert!(matches!(items[1], TranscriptItem::Request { state: RequestState::Cancelled, .. }));
            assert!(matches!(items[2], TranscriptItem::Tool { ok: Some(false), .. }));
        }
        Ok(())
    }
}
