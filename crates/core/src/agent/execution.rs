use super::*;

async fn external_input(conv: &Conversation) -> Result<Option<&'static str>> {
    Ok(if conv.apply_steering().await? {
        Some("steering")
    } else if conv.apply_reports().await? {
        Some("subagent")
    } else {
        None
    })
}

impl Runner<'_> {
    pub(super) async fn execute(
        &self,
        command: Option<&unum_proto::client::ChatCommand>,
        resume: bool,
    ) -> Result<Outcome> {
        let Self { turn, worker, .. } = *self;
        let conv = turn.conv;

        let dialog = worker.filter(|w| w.background);
        let mut previews = crate::media::Previews::new(&turn.server.attachments);
        let mut stop = conv.stop_signal();
        // Progress is telemetry, not a budget. Stop on completion, cancellation or error.
        let mut step = 0_u32;
        let mut rejected_audio = false;
        // Provider limits may depend on the current batch. Never change the model catalog.
        let mut image_edge = None;
        let mut rejected_images = false;
        let mut steered = None;
        let mut llm = turn.llm.for_run();
        let mut goal = goal::Run::default();
        let mut goal_mode = worker.is_none() && command.is_none() && conv.active_goal().is_some();
        loop {
            // The prompt belongs to the turn. Re-evaluate tool availability and
            // authorization on each request, not project files or skill text:
            // a tool must not inject new instructions into its own running turn.
            let live;
            let prepared;
            let refreshed;
            let active = if step == 0 {
                self
            } else {
                live = Turn {
                    policy: turn.current_policy().await?,
                    skill_access: turn.store.skill_access().await,
                    mcp_access: turn.store.mcp_access().await,
                    ..*turn
                };
                prepared = tokio::select! {
                    _ = stopped(&mut stop) => return Ok(Outcome::Cancelled),
                    result = async {
                        live.mcp.rediscover(false).await;
                        let mut next=registry(&live).await?;
                        next.folder=self.manifest.folder.clone();
                        if !skill_tools::Permissions::new(&live.policy,live.skill_access).project()
                            && let Some(folder)=&mut next.folder {folder.skills.clear();}
                        // Keep live authorization and metadata for tool dispatch, but
                        // do not add or replace model-facing skill text mid-turn.
                        let visible = next.skills.restrict_prompt_to(&self.manifest.skills);
                        let system=render_manifest_with_skills(&live,&next,&visible,|_,_,_|{}).await?;
                        Ok::<_,anyhow::Error>((system,next))
                    } => result?,
                };
                refreshed = Runner { turn: &live, manifest: &prepared.1, system: &prepared.0, worker };
                &refreshed
            };
            let (turn, mcp) = (active.turn, &active.mcp);
            if goal_mode && !active.specs.iter().any(|s| s.function.name == "goal_update") {
                conv.pause_goal("Goal tool unavailable").await?;
                return Ok(Outcome::Cancelled);
            }
            let (system, specs) = (active.system, active.specs.as_slice());
            if let Some(w) = worker {
                w.step(step.saturating_add(1));
            }
            use unum_proto::client::Phase;
            if step > 0 {
                conv.progress(Phase::Reviewing, None);
            }
            step = step.saturating_add(1);
            let summary_id = Uuid::new_v4();
            let mut recovered = false;
            let mut overflow = false;
            let mut emitted = false;
            // Pick up input received during preparation as well. Consume at most
            // one steering batch per generation, including final-answer extensions.
            let worker_input = if let Some(w) = dialog {
                w.parent.apply_worker_messages(w.id(), conv, std::sync::Arc::downgrade(turn.server)).await?
            } else {
                false
            };
            if steered.is_none() {
                if worker_input {
                    steered = Some("steering");
                } else if worker.is_none() && command.is_none() {
                    steered = external_input(conv).await?;
                }
            }
            if steered.is_some() {
                goal.reset();
                llm.next_message();
            }
            let source = steered
                .take()
                .or_else(|| if goal.continuing { Some("goal") } else { (step > 1).then_some("tool") });
            crate::turn_log::step(step, source);
            let mut manager = crate::context::Manager::for_chat(Some(conv), &llm, system, specs)?;
            let mut resized = false;
            let reply = loop {
                manager.disable_audio = rejected_audio;
                manager = manager.with_images(&turn.server.attachments, !rejected_images);
                let (mut messages, usage, checkpoint) = tokio::select! {
                    biased;
                    _=stopped(&mut stop)=>return Ok(Outcome::Cancelled),
                    result=manager.prepare(conv,command,std::mem::take(&mut overflow))=>result?,
                };
                if let Some(cp) = checkpoint {
                    conv.checkpoint(cp).await?;
                    conv.progress(Phase::Preparing, None);
                }
                if command.is_some() {
                    return Ok(Outcome::Completed(String::new()));
                }
                if goal.continuing {
                    messages.push(crate::llm::Message::user(reference::goal::CONTINUE));
                }
                if resume && step == 1 {
                    messages.push(crate::llm::Message::user(reference::continuation::RESUME));
                }
                let has_images = messages.iter().any(|m| m.media.iter().any(|p| !p.source.audio()));
                let has_audio = messages.iter().any(|m| m.media.iter().any(|p| p.source.audio()));
                let inference = async {
                    crate::media::hydrate(&turn.server.attachments, &mut messages, image_edge).await?;
                    let active_goal = goal_mode && conv.goal_status() == Some(GoalStatus::Active);
                    llm.chat_stream_with_goal(
                        active_goal,
                        &messages,
                        specs,
                        None,
                        |t| {
                            conv.on_text(t);
                            if let Some(w) = worker {
                                w.text(t, !emitted);
                                emitted |= !t.is_empty();
                            }
                        },
                        |name| {
                            if let Some(name) = name {
                                conv.progress(
                                    Phase::Generating,
                                    specs
                                        .iter()
                                        .find(|s| s.function.name == name)
                                        .map(|s| s.function.name.as_str())
                                        .or_else(|| active.catalog.contains(name).then_some(name)),
                                );
                            } else {
                                conv.progress(Phase::Reasoning, None);
                            }
                        },
                        |s| conv.summary_delta(summary_id, s),
                    )
                    .await
                };
                let result = tokio::select! {
                    biased;
                    _ = stopped(&mut stop) => {
                        conv.commit_partial().await;
                        return Ok(Outcome::Cancelled);
                    }
                    r = inference => r,
                };
                match result {
                    Err(e) if !resized && e.is::<crate::llm::ImageEdgeLimit>() => {
                        let edge = e.downcast_ref::<crate::llm::ImageEdgeLimit>().unwrap().0;
                        if !messages
                            .iter()
                            .flat_map(|m| &m.media)
                            .any(|p| !p.source.audio() && p.width.max(p.height) > edge)
                        {
                            return Err(e);
                        }
                        image_edge = Some(edge);
                        resized = true;
                        continue;
                    }
                    Err(e) if has_audio && e.is::<crate::llm::AudioUnsupported>() => {
                        rejected_audio = true;
                        continue;
                    }
                    Err(e) if has_images && e.is::<crate::llm::ImagesUnsupported>() => {
                        rejected_images = true;
                        continue;
                    }
                    Err(e) if !recovered && e.is::<crate::llm::Overflow>() => {
                        recovered = true;
                        overflow = true;
                    }
                    r => {
                        let (reply, actual) = r?;
                        if let Some(w) = worker {
                            w.usage(manager.account(&actual, usage.fixed + usage.history, &reply));
                        } else if !resume && let Some(input) = actual.input {
                            manager.observe(conv, input, &messages, &usage);
                        }
                        break reply;
                    }
                }
            };
            if let Some(w) = worker
                && !emitted
                && let Some(text) = &reply.content
            {
                w.text(text, true);
            }
            conv.commit_reply(&reply).await?;
            if reply.tool_calls.is_empty() {
                if let Some(w) = dialog
                    && !w.parent.close_worker_if_empty(w.id())
                {
                    continue;
                }
                // A steer submitted during streaming extends this run, not the next one.
                if worker.is_none()
                    && let Some(source) = external_input(conv).await?
                {
                    steered = Some(source);
                    continue;
                }
                if goal_mode && goal.after_answer(conv).await? {
                    continue;
                }
                return Ok(Outcome::Completed(reply.content.unwrap_or_default()));
            }
            goal.reset();
            let mut tool_media = Vec::new();
            let mut calls = reply.tool_calls.iter();
            while let Some(call) = calls.next() {
                let id = Uuid::new_v4();
                let resolved =
                    active.catalog.resolve(&active.specs, &call.function.name, &call.function.arguments);
                let (actual, mut args, problem) = match resolved {
                    Ok((name, args)) => (name, args, None),
                    Err(e) => (call.function.name.clone(), Value::Null, Some(e)),
                };
                let name = actual.as_str();
                // A stale scheduled plan cannot actually present an input form.
                if conv.unattended()
                    && crate::host_features::required(name) == crate::host_features::Requirement::UserInput
                {
                    conv.require_attention();
                }
                tools::apply_model_defaults(name, &mut args);
                if problem.is_none()
                    && let Some(project) = turn.project
                {
                    crate::projects::apply_defaults(project, name, &mut args);
                }
                conv.tool_started(id, name, &args);
                if let Some(w) = worker {
                    w.tool(name, &args);
                }
                let mut control = None;
                let mut authorized = false;
                let mut delivered = Vec::new();
                let result = tokio::select! {
                    biased;
                    _ = stopped(&mut stop) => None,
                    r = async {
                        if let Some(e)=&problem {bail!("{e}");}
                        if call.function.name == "tool_execute" {
                            authorize(turn,mcp,"tool_execute",&json!({"name":name,"arguments":args}),worker).await?;
                        }
                        if name=="tool_search" {
                            authorize(turn,mcp,name,&args,worker).await?;
                            return active.catalog.search(&args);
                        }
                        if resume && !repeatable_read(mcp, name) && conv.already_completed(name, &args) {
                            bail!("Already completed. Use the saved result; do not repeat this action.");
                        }
                        if name == "goal_control" {
                            anyhow::ensure!(reply.tool_calls.len()==1, "Call goal_control alone");
                            let current = turn.current_policy().await?;
                            let action = goal::validate_control(conv, &args, &current)?;
                            authorize(turn,mcp,name,&args,worker).await?;
                            control = Some(action);
                            return Ok(String::new());
                        }
                        authorize(turn,mcp,name,&args,worker).await?;
                        authorized = true;
                        if name == "goal_get" {
                            anyhow::ensure!(args == json!({}), "goal_get takes no arguments");
                            return Ok(serde_json::to_string(&conv.current_goal())?);
                        }
                        if name == "goal_create" {
                            anyhow::ensure!(!goal_mode && matches!(conv.goal_status(), None | Some(GoalStatus::Completed)), "Unfinished goal: switch with goal_control action=edit, objective and resume=true");
                            anyhow::ensure!(goal::can_run(&turn.current_policy().await?), "Goal execution unavailable");
                            goal::create(conv, &args).await?;
                            goal_mode = true;
                            return Ok("Goal active. Replies continue until goal_update reports completion or a blocker.".into());
                        }
                        if name == "goal_update" {
                            anyhow::ensure!(goal_mode && conv.goal_status() == Some(GoalStatus::Active), "goal_update requires an active goal");
                            return goal.report(&args, reply.tool_calls.len());
                        }
                        if name == "subagent_notify" {
                            let w = worker.filter(|w| w.background).context("Only live background workers may report")?;
                            anyhow::ensure!(args.as_object().is_some_and(|o| o.len()==1), "Expected only message");
                            w.recheck(turn,name,mcp).await?;
                            return w.parent.notify_parent(w.id(),args["message"].as_str().context("Expected message")?.into()).await;
                        }
                        if name == "subagent_resume" {
                            return crate::subagents::resume(active,id,&args).await;
                        }
                        if name == "subagent_send" {
                            anyhow::ensure!(args.as_object().is_some_and(|o| o.len()==2), "Expected id and message");
                            return conv.send_worker(serde_json::from_value(args["id"].clone())?,args["message"].as_str().context("Expected message")?.into()).await;
                        }
                        if name == "subagent_read" {
                            return crate::subagents::read(conv,&args).await;
                        }
                        if crate::subagents::is_control(name) {
                            if name == "subagent_list" && args == json!({"targets":true}) {
                                return Ok(crate::subagents::directory(&turn.store.agent_profiles().await?));
                            }
                            let (output, ids) = conv.control(name, &args).await?;
                            delivered = ids;
                            return Ok(output);
                        }
                        if name=="subagent_spawn" {
                            return crate::subagents::spawn(active, id, &args).await;
                        }
                        if name=="subagent_run" {
                            return Box::pin(crate::subagents::batch(active, id, &args)).await.map(|out| conv.budget_results(out));
                        }
                        let mut host = CodeHost::new(active);
                        // Keep the browser and capsule dispatch futures off the turn's select stack.
                        let result = crate::runtime::in_execution(id,Box::pin(host.dispatch(name,&args))).await;
                        tool_media.append(&mut host.tool_media);
                        result
                    } => Some(r),
                };
                // Pause/clear may signal our own stop. Finish the serialized write
                // outside select! so cancellation cannot interrupt it mid-commit.
                let result = if let Some((action, expected)) = control {
                    let result = match &action {
                        goal::Action::Resume => conv.resume_goal(&expected).await.map(|()| true),
                        goal::Action::Edit { objective, resume } => {
                            conv.edit_goal(&expected, objective, *resume).await
                        }
                        _ => conv
                            .stop_or_clear_goal(action == goal::Action::Clear, Some(&expected))
                            .await
                            .map(|()| false),
                    };
                    Some(result.map(|active| {
                        goal_mode = active;
                        match (&action, active) {
                            (goal::Action::Edit { .. }, true) => {
                                "Goal updated and active. Continue toward the new objective."
                            }
                            (goal::Action::Edit { .. }, false) => "Goal updated. It is not running.",
                            (_, true) => "Goal resumed. Continue from saved progress.",
                            _ => "Goal control applied.",
                        }
                        .into()
                    }))
                } else {
                    result
                };
                // Track before any early return, including failed unattended calls.
                previews.track(&tool_media);
                // A cancelled handoff must not run later tool calls in the same
                // model response, even when the model requested them in advance.
                let result = if problem.is_none()
                    && worker.is_none()
                    && ((name == "browser_request_help"
                        && matches!(&result, Some(Err(e)) if e.is::<crate::browser::HandoffCancelled>()))
                        || (name == "subagent_wait" && *stop.borrow()))
                {
                    None
                } else {
                    result
                };
                // Never log unrecognized model-provided names or tool arguments.
                let logged_name = if problem.is_none() { name } else { "unknown" };
                let Some(result) = result else {
                    crate::turn_log::tool(logged_name, false);
                    if worker.is_none() && name == "browser_request_help" && *stop.borrow() {
                        turn.browsers.close(conv.id).await;
                    }
                    conv.tool_finished(id, &call.id, false, CANCELLED.into()).await;
                    for rest in calls {
                        let id = Uuid::new_v4();
                        let args = serde_json::from_str(&rest.function.arguments).unwrap_or(Value::Null);
                        conv.tool_started(id, &rest.function.name, &args);
                        conv.tool_finished(id, &rest.id, false, CANCELLED.into()).await;
                    }
                    conv.commit_tool_media(tool_media).await;
                    return Ok(Outcome::Cancelled);
                };
                let (ok, output, model_only) = match result {
                    // Only annotate direct model reads after authorization and rendering.
                    // Code and capsule callers always receive the literal file.
                    Ok(o) if name == "skill_read" => {
                        let unchanged = conv.skill_in_context(&args, &o);
                        (true, skill_tools::model_read(&args, o, unchanged), None)
                    }
                    Ok(o) => (true, o, None),
                    Err(e) => {
                        let (visible, model_only) = tool_failure(id, &e);
                        (false, visible, model_only)
                    }
                };
                crate::turn_log::tool(logged_name, ok);
                if let Some(w) = worker {
                    w.output(ok, &output);
                }
                // An ordinary authorized tool error is evidence, not a reason to kill
                // a scheduled agent. Never continue through a missing approval.
                if conv.unattended()
                    && (conv.needs_attention()
                        || (!ok && !authorized && problem.is_none() && name != "tool_search"))
                {
                    conv.finish_tool_result(id, &call.id, false, output.clone(), model_only).await;
                    for rest in calls {
                        let id = Uuid::new_v4();
                        conv.tool_started(id, &rest.function.name, &Value::Null);
                        conv.tool_finished(id, &rest.id, false, CANCELLED.into()).await;
                    }
                    bail!("{output}");
                }
                if delivered.is_empty() {
                    conv.finish_tool_result(id, &call.id, ok, output, model_only).await;
                } else {
                    conv.finish_wait(id, &call.id, output, &delivered).await?;
                }
            }
            // A user image part must never split an assistant/tool result batch.
            conv.commit_tool_media(tool_media).await;
            // The next iteration can now steer without splitting a tool-call batch.
        }
    }
}
