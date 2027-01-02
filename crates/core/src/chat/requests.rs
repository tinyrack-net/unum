use super::*;

impl Conversation {
    pub(super) fn set_request_state(st: &mut State, id: Uuid, new: RequestState) -> bool {
        for (index, item) in st.stored.items.iter_mut().enumerate().rev() {
            if let TranscriptItem::Request { id: rid, state, .. } = item
                && *rid == id
            {
                if !matches!(state, RequestState::Pending) {
                    return false;
                }
                st.persisted.mark(index);
                *state = new;
                return true;
            }
        }
        false
    }

    pub(crate) fn already_completed(&self, name: &str, args: &serde_json::Value) -> bool {
        self.with(|s| s.stored.already_completed(name, args))
    }
    pub fn unattended(&self) -> bool {
        self.with(|s| s.unattended)
    }
    pub(crate) fn require_attention(&self) {
        self.with(|s| s.attention = true);
        self.stop();
    }
    pub fn needs_attention(&self) -> bool {
        self.with(|s| s.attention)
    }
    /// Shows a request to the user and waits for the answer or stop signal.
    pub(crate) async fn ask(&self, request: RequestKind) -> Option<Answer> {
        self.ask_for(request, false).await
    }
    pub(crate) async fn ask_for(&self, request: RequestKind, detached: bool) -> Option<Answer> {
        self.ask_bound(request, detached, None).await
    }
    pub(crate) async fn ask_sign_in(&self, request: RequestKind, page_origin: String) -> Option<Answer> {
        self.ask_bound(request, false, Some(page_origin)).await
    }
    async fn ask_bound(
        &self,
        request: RequestKind,
        detached: bool,
        page_origin: Option<String>,
    ) -> Option<Answer> {
        if self.unattended() {
            self.require_attention();
            return None;
        }
        let id = Uuid::new_v4();
        let (tx, rx) = oneshot::channel();
        // An individual delegation can be cancelled while its parent stays live.
        struct Pending<'a>(&'a Conversation, Uuid);
        impl Drop for Pending<'_> {
            fn drop(&mut self) {
                self.0.with(|st| {
                    if st.waiting.remove(&self.1).is_some()
                        && Conversation::set_request_state(st, self.1, RequestState::Cancelled)
                    {
                        self.0.emit_locked(
                            st,
                            CoreToClient::RequestUpdated { id: self.1, state: RequestState::Cancelled },
                        );
                    }
                });
            }
        }
        let _pending = Pending(self, id);
        // A detached approval can race a staged queue promotion or admission.
        let guard = self.save.lock().await;
        if (!detached && *self.stop.borrow()) || self.with(|st| st.deleted) {
            return None;
        }
        self.with(|st| {
            // Split the display only, never the model-facing assistant message.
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
            st.waiting.insert(id, Waiter { tx, page_origin });
            st.stored.items.push(TranscriptItem::Request {
                id,
                request: request.clone(),
                state: RequestState::Pending,
            });
            self.emit_locked(st, CoreToClient::Request { id, request });
        });
        if let Err(e) = self.save_locked(&guard, None, &[], None, None).await {
            warn!(id=%self.id,"saving approval failed: {e:#}");
            return None;
        }
        drop(guard);
        // The outer worker select drops Pending when this worker is cancelled.
        if detached {
            return rx.await.ok();
        }
        let mut stop = self.stop_signal();
        tokio::select! {
            answer = rx => answer.ok(),
            _ = crate::agent::stopped(&mut stop) => None,
        }
    }

    pub(crate) fn browser_turn(&self) -> Option<Uuid> {
        self.with(|s| s.status.turn_id)
    }
    pub(crate) fn browser_key(&self, id: Uuid) -> Option<[u8; 32]> {
        self.with(|s| {
            s.stored.items.iter().rev().find_map(|item| match item {
                TranscriptItem::Request {
                    id: rid,
                    request: RequestKind::BrowserHelp { public_key, .. },
                    state: RequestState::Pending,
                } if *rid == id => Some(*public_key),
                _ => None,
            })
        })
    }
    pub(crate) fn browser_pending(&self, id: Uuid) -> bool {
        self.with(|st| st.waiting.contains_key(&id) && st.stored.items.iter().rev().any(|item| matches!(item,
            TranscriptItem::Request{id:rid,request:RequestKind::BrowserHelp{..},state:RequestState::Pending} if *rid==id)))
    }

    pub(crate) fn browser_returned(&self, id: Uuid) -> Result<()> {
        self.with(|st| {
            if !Self::set_request_state(st, id, RequestState::Answered) {
                bail!("handoff ended")
            }
            self.emit_locked(st, CoreToClient::RequestUpdated { id, state: RequestState::Answered });
            if let Some(Waiter { tx, .. }) = st.waiting.remove(&id) {
                let _ = tx.send(Answer::Done);
            }
            Ok(())
        })
    }

    /// Answers a pending request. Credential values go to the vault here and
    /// are dropped; only the new secret id is kept.
    pub async fn respond(&self, vault: &Vault, id: Uuid, response: RequestResponse) -> Result<()> {
        let request = self.with(|st| {
            st.stored.items.iter().rev().find_map(|item| match item {
                TranscriptItem::Request { id: rid, request, state: RequestState::Pending } if *rid == id => {
                    Some(request.clone())
                }
                _ => None,
            })
        });
        let Some(request) = request else { bail!("this request was already answered") };
        let (state, answer) = match (&request, response) {
            (_, RequestResponse::Dismiss) => (RequestState::Dismissed, Answer::Dismissed),
            (RequestKind::Approval { tool, .. }, RequestResponse::ApproveCapsule)
                if tool == "capsule_save" =>
            {
                (RequestState::Approved, Answer::ApprovedCapsule)
            }
            (RequestKind::Approval { .. }, RequestResponse::Approve) => {
                (RequestState::Approved, Answer::Approved)
            }
            (RequestKind::Approval { remember_chat: true, .. }, RequestResponse::ApproveChat) => {
                (RequestState::Approved, Answer::ApprovedChat)
            }
            (RequestKind::Approval { remember_service: true, .. }, RequestResponse::ApproveService) => {
                (RequestState::Approved, Answer::ApprovedService)
            }
            (
                RequestKind::Approval { subject: Some(_), remember_tool: true, .. },
                RequestResponse::ApproveTool,
            ) => (RequestState::Approved, Answer::ApprovedTool),
            (RequestKind::Approval { .. }, RequestResponse::Deny) => (RequestState::Denied, Answer::Denied),
            (RequestKind::Choice { options, .. }, RequestResponse::Choose { option })
                if option < options.len() =>
            {
                (RequestState::Chosen { option }, Answer::Chosen(option))
            }
            (RequestKind::Questions { questions }, RequestResponse::Answers { answers }) => {
                let answers = crate::agent::questions::check(questions, answers)?;
                (RequestState::Replied { answers: answers.clone() }, Answer::Answers(answers))
            }
            (RequestKind::AccountChoice { accounts, .. }, RequestResponse::Choose { option })
                if option < accounts.len() =>
            {
                (RequestState::Chosen { option }, Answer::Chosen(option))
            }
            (
                RequestKind::Credential { name, origins, fields: spec, secret_kind, sign_in },
                RequestResponse::Credential { mut fields },
            ) => {
                for f in spec {
                    if !f.optional && fields.get(&f.name).is_none_or(|v| v.is_empty()) {
                        bail!("{} is required", f.label);
                    }
                }
                // Only the fields the request asked for are stored.
                fields.retain(|k, v| spec.iter().any(|f| &f.name == k) && !v.is_empty());
                let put =
                    PutSecret { kind: *secret_kind, name: name.clone(), origins: origins.clone(), fields };
                let info = if *sign_in {
                    let page_origin = self
                        .with(|st| st.waiting.get(&id).and_then(|w| w.page_origin.clone()))
                        .context("browser sign-in is no longer pending")?;
                    vault.browser_logins().create_login(&put, &page_origin).await
                } else {
                    vault.create(&put).await
                }
                .context("could not store the credential")?;
                (RequestState::Stored { secret: info.id }, Answer::Stored(info.id))
            }
            (RequestKind::Verification { .. }, RequestResponse::Verification { sealed_code })
                if (52..=60).contains(&sealed_code.len()) =>
            {
                (RequestState::Answered, Answer::Verification(sealed_code))
            }
            (RequestKind::McpConnect { .. }, RequestResponse::Connected) => {
                (RequestState::Connected, Answer::Connected)
            }
            (RequestKind::McpConnect { .. }, RequestResponse::ConnectionFailed) => {
                (RequestState::ConnectionFailed, Answer::ConnectionFailed)
            }
            (RequestKind::McpForm { fields, .. }, RequestResponse::Form { values }) => {
                for f in fields {
                    if f.required && values.get(&f.name).is_none_or(|v| v.is_null() || v == "") {
                        bail!("{} is required", f.label);
                    }
                }
                // Only the fields the service asked for go back to it.
                let values =
                    values.into_iter().filter(|(k, _)| fields.iter().any(|f| &f.name == k)).collect();
                (RequestState::Answered, Answer::Form(values))
            }
            (RequestKind::McpLink { .. }, RequestResponse::Done) => (RequestState::Answered, Answer::Done),
            _ => bail!("this answer does not fit the request"),
        };
        let guard = self.save.lock().await;
        let waiter = self
            .with(|st| {
                if st.deleted || !Self::set_request_state(st, id, state.clone()) {
                    return None;
                }
                st.waiting.remove(&id)
            })
            .context("this request was already answered")?;
        // Never release an approval to a worker if its decision could not be saved.
        if let Err(e) = self.save_locked(&guard, None, &[], None, None).await {
            self.with(|st| {
                if let Some((index, TranscriptItem::Request { state, .. })) =
                    st.stored.items.iter_mut().enumerate().rev().find(
                        |(_, item)| matches!(item, TranscriptItem::Request { id: rid, .. } if *rid == id),
                    )
                {
                    *state = RequestState::Cancelled;
                    st.persisted.mark(index);
                    self.emit_locked(st, CoreToClient::RequestUpdated { id, state: RequestState::Cancelled });
                }
            });
            return Err(e);
        }
        self.notify(CoreToClient::RequestUpdated { id, state });
        let _ = waiter.tx.send(answer);
        Ok(())
    }
}
