use super::*;

pub(super) async fn mark_read(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(body): Json<unum_proto::client::ReadConversation>,
) -> Result<StatusCode, ApiError> {
    if let Some(c) = app.conversations.get(id).await?
        && c.mark_read(body.result_seq).await?
    {
        return Ok(StatusCode::NO_CONTENT);
    }
    Err(ApiError::new(StatusCode::NOT_FOUND, "conversation not found"))
}

pub(super) async fn list_conversations(
    Extension(app): Extension<AppState>,
    _: Authed,
) -> ApiResult<Vec<ConversationSummary>> {
    Ok(Json(app.conversations.list().await?))
}

pub(super) async fn conversation_page(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<ConversationPageQuery>,
) -> ApiResult<ConversationPage> {
    let page = chat::PageRequest::try_from(query).map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(app.conversations.page(page).await?))
}

pub(super) async fn transcript_page(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::TranscriptQuery>,
) -> ApiResult<unum_proto::client::TranscriptPage> {
    let limit = query.limit.unwrap_or(50);
    if !(1..=200).contains(&limit) || query.before == 0 {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "invalid transcript window"));
    }
    let mut page = app
        .conversations
        .transcript_window(
            id,
            false,
            Some(query.before),
            limit,
            chat::Window::page(query.bounded_items, query.lazy_tools),
        )
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such page"))?;
    app.attachments.mark_removed(id, &mut page.items).await?;
    CompactChat::default().compact_items(&mut page.items);
    Ok(Json(page))
}

pub(super) async fn conversation_summary(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> ApiResult<ConversationSummary> {
    app.conversations
        .summary(id)
        .await?
        .map(Json)
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such conversation"))
}

pub(super) async fn list_archived(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::ArchiveQuery>,
) -> ApiResult<ArchiveList> {
    let page =
        chat::ArchiveRequest::try_from(query).map_err(|e| ApiError::new(StatusCode::BAD_REQUEST, e))?;
    Ok(Json(app.conversations.archive_page(page).await?))
}

pub(super) async fn archive_count(
    Extension(app): Extension<AppState>,
    _: Authed,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::ArchiveCountQuery>,
) -> ApiResult<i64> {
    match (query.project, query.days) {
        (Some(project), None) => Ok(Json(app.conversations.project_archive_count(project).await?)),
        (None, Some(days @ (7 | 30 | 90 | 180 | 365))) => Ok(Json(app.conversations.due_count(days).await?)),
        _ => Err(ApiError::new(StatusCode::BAD_REQUEST, "expected project or retention days")),
    }
}

pub(super) async fn archived_items(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    axum::extract::Query(query): axum::extract::Query<unum_proto::client::ArchiveTranscriptQuery>,
) -> ApiResult<unum_proto::client::TranscriptPage> {
    let limit = query.limit.unwrap_or(50);
    if !(1..=200).contains(&limit) || query.before == Some(0) {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "invalid transcript window"));
    }
    let mut page = app
        .conversations
        .transcript_window(
            id,
            true,
            query.before,
            limit,
            chat::Window::page(query.bounded_items, query.lazy_tools),
        )
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "no such archived conversation"))?;
    app.attachments.mark_removed(id, &mut page.items).await?;
    Ok(Json(page))
}

pub(super) async fn archive_conversation(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if !app.conversations.archive(id).await.map_err(|e| ApiError::new(StatusCode::CONFLICT, e))? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "no such conversation"));
    }
    app.browsers.close(id).await;
    let _ = app.archives().send(());
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn restore_conversation(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if !app.conversations.restore(id).await.map_err(|e| ApiError::new(StatusCode::CONFLICT, e))? {
        return Err(ApiError::new(StatusCode::NOT_FOUND, "no such archived conversation"));
    }
    let _ = app.archives().send(());
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn set_retention(
    Extension(app): Extension<AppState>,
    _: Authed,
    Json(req): Json<PutArchiveRetention>,
) -> Result<StatusCode, ApiError> {
    app.conversations
        .set_archive_days(req.days, req.max_deletions)
        .await
        .map_err(|e| ApiError::new(StatusCode::CONFLICT, e))?;
    let _ = app.archives().send(());
    Ok(StatusCode::NO_CONTENT)
}

pub(super) async fn branch_conversation(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<unum_proto::client::BranchRequest>,
) -> ApiResult<ConversationSummary> {
    let source = app
        .conversations
        .get(id)
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "Unknown conversation"))?;
    // Legacy clients promise a separate chat in their confirmation dialog.
    if req.regenerate {
        return Err(ApiError::new(StatusCode::BAD_REQUEST, "Update Unum to regenerate in place"));
    }
    let fork = app.conversations.branch(&source, &req, &app.attachments).await.map_err(branch_error)?;
    Ok(Json(fork.summary()))
}

fn branch_error(err: anyhow::Error) -> ApiError {
    if err.is::<chat::InvalidBranch>() {
        ApiError::new(StatusCode::BAD_REQUEST, err)
    } else {
        ApiError::from(err)
    }
}

pub(super) async fn regenerate_conversation(
    Extension(app): Extension<AppState>,
    Authed(session): Authed,
    Path(id): Path<Uuid>,
    Json(req): Json<unum_proto::client::BranchRequest>,
) -> ApiResult<ConversationSummary> {
    let source = app
        .conversations
        .get(id)
        .await?
        .ok_or_else(|| ApiError::new(StatusCode::NOT_FOUND, "Unknown conversation"))?;
    // A disconnected HTTP client must not cancel a rewrite between swapping
    // the live state, committing it, and starting the turn.
    tokio::spawn(async move { regenerate(app, session.id, source, req).await })
        .await
        .map_err(anyhow::Error::from)?
}

async fn regenerate(
    app: AppState,
    session: Uuid,
    source: Arc<Conversation>,
    req: unum_proto::client::BranchRequest,
) -> ApiResult<ConversationSummary> {
    let id = source.id;
    let plan = app.conversations.regeneration(&source, &req, &app.attachments).await.map_err(branch_error)?;
    let selection = plan.route().map(|m| ModelSelection::Pinned {
        agent_id: m.agent_id,
        provider: m.provider,
        model: m.model,
        context_window: m.context_window,
        effort: m.effort,
    });
    let (llm, model) = resolve_model(&app, Some(&source), selection).await.map_err(anyhow::Error::msg)?;
    let mut deps = turn_deps(&app, &source, llm(id), model.agent_id).await?;
    deps.session = Some(session);
    plan.start(model).await?;
    let summary = source.summary();
    tokio::spawn(async move {
        let _ = chat::execute_turn(source, deps, None, None).await;
    });
    Ok(Json(summary))
}

pub(super) async fn delete_conversation(
    Extension(app): Extension<AppState>,
    _: Authed,
    Path(id): Path<Uuid>,
) -> Result<StatusCode, ApiError> {
    if app.conversations.delete(id).await? {
        let _ = app.archives().send(());
        app.browsers.close(id).await;
        Ok(StatusCode::NO_CONTENT)
    } else {
        Err(ApiError::new(StatusCode::NOT_FOUND, "no such conversation"))
    }
}
