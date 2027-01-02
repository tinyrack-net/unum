use super::*;

impl Conversation {
    // Tokenize only the appended record, outside the conversation lock.
    pub(super) async fn priced(&self, message: Message) -> (Message, usize) {
        let Some(model) = self.with(|st| st.stored.usage.as_ref().map(|u| u.model.clone())) else {
            return (message, 0);
        };
        tokio::task::spawn_blocking(move || {
            let mut message = message;
            // Price the provider projection, not the internal history marker.
            let report = message.role == "subagent_report";
            if report {
                message.role = "user".into();
            }
            let cost = crate::context::message_cost(crate::context::tokenizer_for(&model), &message);
            if report {
                message.role = "subagent_report".into();
            }
            (message, cost)
        })
        .await
        .expect("message tokenizer")
    }
    pub(super) fn append(&self, st: &mut State, (message, cost): (Message, usize)) {
        st.stored.history.push(message);
        st.stream = StreamCost::default();
        if let Some(usage) = &mut st.stored.usage {
            usage.history += cost;
            let len = st.stored.history.len();
            st.costs.select(crate::context::tokenizer_for(&usage.model), len);
            // Image costs depend on the current vision and attachment projection.
            if st.stored.history[len - 1].media.is_empty() {
                st.costs.values[len - 1] = cost;
            }
            self.publish_usage(st);
        }
    }
    pub(crate) fn notify(&self, event: CoreToClient) {
        self.with(|st| self.emit_locked(st, event));
    }

    pub(crate) fn stop_signal(&self) -> watch::Receiver<bool> {
        self.stop.subscribe()
    }

    pub(super) fn end_reasoning(&self, st: &mut State) {
        if let Some(start) = st.reasoning_since.take() {
            let seconds = start.elapsed().as_secs();
            if seconds > 0 {
                st.stored.items.push(TranscriptItem::Thought { seconds });
                self.emit_locked(st, CoreToClient::Thought { seconds });
            }
        }
    }

    pub(crate) fn progress(&self, phase: Phase, tool: Option<&str>) {
        self.with(|st| {
            if st.activity.is_none() {
                return;
            }
            if phase == Phase::Reasoning {
                st.reasoning_since.get_or_insert_with(std::time::Instant::now);
            } else {
                self.end_reasoning(st);
            }
            let activity = st.activity.as_mut().unwrap();
            let time = now();
            // Signal liveness on actual deltas, not on a synthetic timer.
            if activity.phase == phase
                && activity.tool.as_deref() == tool
                && time.saturating_sub(activity.updated_at) < 4
            {
                return;
            }
            if activity.phase != phase
                && !self.ephemeral
                && !st.stored.scheduled
                && let Some(turn_id) = st.status.turn_id
            {
                self.sidebar.progress(self.id, turn_id, phase.clone());
            }
            activity.phase = phase;
            activity.tool = tool.map(str::to_owned);
            activity.updated_at = time;
            let activity = activity.clone();
            self.emit_locked(st, CoreToClient::Activity { activity });
        });
    }

    pub(crate) fn summary_delta(&self, id: Uuid, text: &str) {
        self.progress(Phase::Reasoning, None);
        self.with(|st| {
            // Keep the transcript ordered even if a provider interleaves text.
            if let Some(p) = &st.partial {
                let tail = &p[st.displayed..];
                if !tail.trim().is_empty() {
                    st.stored.items.push(TranscriptItem::Assistant {
                        text: tail.to_owned(),
                        usage_calls: vec![],
                        usage_total: None,
                    });
                }
                st.displayed = p.len();
            }
            match st.stored.items.last_mut() {
                Some(TranscriptItem::Summary { id: prev, text: s }) if *prev == id => {
                    s.push_str(text);
                    st.persisted.mark(st.stored.items.len() - 1);
                }
                _ => st.stored.items.push(TranscriptItem::Summary { id, text: text.into() }),
            }
            self.emit_locked(st, CoreToClient::SummaryDelta { id, text: text.into() });
        });
    }

    pub(crate) fn on_text(&self, text: &str) {
        self.progress(Phase::Responding, None);
        self.with(|st| {
            if st.partial.get_or_insert_default().len() == st.displayed {
                self.emit_locked(st, CoreToClient::AssistantStart);
            }
            st.partial.as_mut().unwrap().push_str(text);
            self.emit_locked(
                st,
                CoreToClient::AssistantDelta {
                    text: text.to_string(),
                    usage_calls: vec![],
                    usage_total: None,
                },
            );
            // A transient overlay: never persist uncommitted tokens. Use a
            // constant-time approximation during streaming; commit replaces it
            // with one exact local tokenization outside the lock.
            if st.stored.usage.is_none() {
                return;
            }
            let now = std::time::Instant::now();
            let last = st.stream.last.get_or_insert(now);
            if now.duration_since(*last) < std::time::Duration::from_millis(200) {
                return;
            }
            *last = now;
            st.stream.tokens = st.partial.as_ref().unwrap().len().div_ceil(4);
            self.publish_usage(st);
        });
    }

    /// Commits the model's reply of one step.
    pub(crate) async fn commit_reply(&self, reply: &Message) -> Result<()> {
        let priced = self.priced(reply.clone()).await;
        self.with(|st| {
            self.append(st, priced);
            let streamed = st.partial.take().unwrap_or_default();
            let offset = std::mem::take(&mut st.displayed);
            let text = if streamed.trim().is_empty() {
                let fallback = reply.content.clone().unwrap_or_default();
                if !fallback.trim().is_empty() {
                    self.emit_locked(st, CoreToClient::AssistantStart);
                    self.emit_locked(
                        st,
                        CoreToClient::AssistantDelta {
                            text: fallback.clone(),
                            usage_calls: vec![],
                            usage_total: None,
                        },
                    );
                }
                fallback
            } else {
                streamed[offset..].to_owned()
            };
            if !text.trim().is_empty() {
                st.stored.items.push(TranscriptItem::Assistant {
                    text,
                    usage_calls: vec![],
                    usage_total: None,
                });
            } else if offset == 0 || streamed.trim().is_empty() {
                return;
            }
            // Tool steps contribute to the eventual answer, not its preamble.
            // A summary or request can have flushed the last text before commit.
            if reply.tool_calls.is_empty()
                && let Some((index, TranscriptItem::Assistant { usage_calls, usage_total, .. })) = st
                    .stored
                    .items
                    .iter_mut()
                    .enumerate()
                    .rev()
                    .find(|(_, item)| matches!(item, TranscriptItem::Assistant { .. }))
            {
                let calls = crate::turn_log::take_usage();
                if !calls.is_empty() {
                    usage::add(&mut st.persisted.total, &calls);
                    let snapshot = Box::new(st.persisted.total.clone());
                    *usage_total = Some(snapshot.clone());
                    *usage_calls = calls.clone();
                    st.persisted.mark(index);
                    self.emit_locked(
                        st,
                        CoreToClient::AssistantDelta {
                            text: String::new(),
                            usage_calls: calls,
                            usage_total: Some(snapshot),
                        },
                    );
                } else {
                    st.persisted.total.partial = true;
                }
            }
        });
        // Do not dispatch a tool unless the pending invocation is durable.
        self.persist().await
    }

    /// Keeps text streamed before a stop or an error as an assistant message.
    pub(crate) async fn commit_partial(&self) {
        let Some(text) = self.with(|st| st.partial.clone()) else { return };
        let priced =
            if text.trim().is_empty() { None } else { Some(self.priced(Message::assistant(text)).await) };
        self.with(|st| {
            let text = st.partial.take().unwrap_or_default();
            let tail = &text[std::mem::take(&mut st.displayed)..];
            if !tail.trim().is_empty() {
                st.stored.items.push(TranscriptItem::Assistant {
                    text: tail.to_owned(),
                    usage_calls: vec![],
                    usage_total: None,
                });
            }
            if let Some(priced) = priced {
                st.persisted.total.partial = true;
                self.append(st, priced);
            } else if std::mem::take(&mut st.stream).tokens != 0 {
                self.publish_usage(st);
            }
        });
        self.persist_logged().await;
    }

    pub(crate) fn tool_started(&self, id: Uuid, name: &str, arguments: &serde_json::Value) {
        // Transcript activity is not model context. Never duplicate page contents,
        // typed values, login references or full URLs in the UI history.
        let safe;
        let arguments = if name.starts_with("browser_") {
            safe = serde_json::Value::Object(
                arguments
                    .as_object()
                    .into_iter()
                    .flatten()
                    .filter(|(k, _)| matches!(k.as_str(), "profile" | "tab" | "ref" | "submit"))
                    .map(|(k, v)| (k.clone(), v.clone()))
                    .collect(),
            );
            &safe
        } else {
            arguments
        };
        self.progress(Phase::Executing, Some(name));
        // The turn may have waited for the user. Each call reports its own start.
        let started_at = Some(now());
        self.with(|st| {
            st.stored.items.push(TranscriptItem::Tool {
                id,
                name: name.to_string(),
                arguments: arguments.clone(),
                ok: None,
                output: None,
                started_at,
            });
            self.emit_locked(
                st,
                CoreToClient::ToolCall {
                    id,
                    name: name.to_string(),
                    arguments: arguments.clone(),
                    started_at,
                },
            );
        });
    }

    pub(crate) async fn show_attachments(&self, files: &[unum_proto::client::Attachment]) -> Result<()> {
        self.save_with(None, files, None).await
    }

    /// Shows an image in the transcript (not sent to the model).
    pub(crate) async fn show_image(&self, mime: &str, data: &str) {
        use base64::Engine;
        let size = base64::engine::general_purpose::STANDARD.decode(data).ok().and_then(|bytes| {
            image::ImageReader::new(std::io::Cursor::new(bytes))
                .with_guessed_format()
                .ok()?
                .into_dimensions()
                .ok()
        });
        self.with(|st| {
            st.stored.items.push(TranscriptItem::Image { mime: mime.into(), data: data.into(), size });
            self.emit_locked(st, CoreToClient::Image { mime: mime.into(), data: data.into(), size });
        });
        self.persist_logged().await;
    }

    pub(crate) async fn tool_finished(&self, id: Uuid, call_id: &str, ok: bool, output: String) {
        self.finish_tool_result(id, call_id, ok, output, None).await;
    }

    pub(crate) async fn finish_tool_result(
        &self,
        id: Uuid,
        call_id: &str,
        ok: bool,
        visible: String,
        model_only: Option<String>,
    ) {
        let content = model_only.unwrap_or_else(|| visible.clone());
        let priced = self.priced(Message::tool(call_id, content)).await;
        self.finish_activity(id, Some(priced), ok, visible);
        self.persist_logged().await;
    }

    /// Model-only companion to captures or explicit reads of published Files.
    /// Called once after all tool results, including any cancelled siblings.
    pub(crate) async fn commit_tool_media(&self, images: Vec<crate::llm::MediaPart>) {
        if images.is_empty() {
            return;
        }
        let mut message = Message::user(reference::attachments::MEDIA);
        message.media = images;
        message.strip_private();
        let priced = self.priced(message).await;
        self.with(|st| self.append(st, priced));
        self.persist_logged().await;
    }

    // Nested calls have UI events but no provider call ID or model history entry.
    pub(crate) fn finish_activity(
        &self,
        id: Uuid,
        priced: Option<(Message, usize)>,
        ok: bool,
        output: String,
    ) {
        self.with(|st| {
            self.publish_tool_result(st, id, ok, output);
            if let Some(priced) = priced {
                self.append(st, priced);
            }
        });
    }

    pub(super) fn publish_tool_result(&self, st: &mut State, id: Uuid, ok: bool, mut output: String) {
        for (index, item) in st.stored.items.iter_mut().enumerate().rev() {
            if let TranscriptItem::Tool { id: tid, name, ok: o, output: out, .. } = item
                && *tid == id
            {
                st.persisted.mark(index);
                if name.starts_with("browser_") {
                    output.clear();
                }
                *o = Some(ok);
                *out = Some(output.clone());
                break;
            }
        }
        self.emit_locked(st, CoreToClient::ToolResult { id, ok, output });
    }
}
