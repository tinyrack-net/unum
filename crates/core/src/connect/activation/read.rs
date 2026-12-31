//! Origin-form Connect reads and typed attachment operations, dispatched locally without bearer authentication.
use super::{Active, Failure};
use crate::api;
use axum::{
    body::Body,
    extract::Request,
    handler::Handler,
    http::{StatusCode, header},
    response::{IntoResponse, Response},
    routing::get_service,
};
use uuid::Uuid;

impl Active {
    async fn checked_scope(&self) -> Result<std::sync::Arc<crate::UserScope>, Response> {
        match self.permitted().await {
            Ok(true) => {
                api::authenticated_scope(&self.root, &self.session).map_err(IntoResponse::into_response)
            }
            Ok(false) | Err(Failure::Denied) => Err(StatusCode::UNAUTHORIZED.into_response()),
            Err(_) => Err(StatusCode::SERVICE_UNAVAILABLE.into_response()),
        }
    }

    pub(super) async fn notifications(
        &self,
        request: unum_proto::connect::http::NotificationRequest,
    ) -> Response {
        let scope = match self.checked_scope().await {
            Ok(scope) => scope,
            Err(response) => return response,
        };
        let response = api::connect::notifications::dispatch(
            scope,
            &self.session,
            Some(self.fingerprint.clone()),
            request,
        )
        .await;
        // Never release a handoff after withdrawal of the device or the transport grant.
        match self.checked_scope().await {
            Ok(_) => response,
            Err(response) => response,
        }
    }

    pub(super) async fn upload(&self, name: String, data: Vec<u8>) -> Response {
        match self.checked_scope().await {
            Ok(scope) => api::connect_upload(scope, self.session.clone(), name, data).await,
            Err(response) => response,
        }
    }

    pub(super) async fn discard(&self, id: Uuid) -> Response {
        match self.checked_scope().await {
            Ok(scope) => api::connect_discard(scope, self.session.clone(), id).await,
            Err(response) => response,
        }
    }

    pub(in crate::connect) async fn read(&self, path: &str, range: Option<&str>) -> Response {
        let scope = match self.checked_scope().await {
            Ok(scope) => scope,
            Err(response) => return response,
        };
        if path == "/api/connect/push-capability" && range.is_none() {
            let Ok(Some(device)) = scope.store.connect_device(self.session.id, &self.fingerprint).await
            else {
                return StatusCode::UNAUTHORIZED.into_response();
            };
            // V1 native provisioning is retired; only the typed v2 channel can opt in.
            let available = false;
            return axum::Json(serde_json::json!({"available":available,"enabled":device.push}))
                .into_response();
        }
        let Some(mut req) = request(path, range) else {
            return StatusCode::BAD_REQUEST.into_response();
        };
        req.extensions_mut().insert(scope);
        req.extensions_mut().insert(self.session.clone());
        get_service(api::connect_read_routes()).call(req, ()).await
    }
}

fn request(path: &str, range: Option<&str>) -> Option<Request> {
    // Match before URI parsing or decoding. No allowed field requires percent escapes.
    let (route, query) = path.split_once('?').map_or((path, None), |(p, q)| (p, Some(q)));
    match route {
        "/api/conversations/page" if query.is_none_or(page_query) => {}
        "/api/projects" if query.is_none_or(|q| page_query(q) && !q.contains("project=")) => {}
        _ if query.is_some() => return None,
        "/api/me" | "/api/status" | "/api/envs" | "/api/conversations" => {}
        _ => {
            let id = if let Some(id) = route.strip_prefix("/api/files/") {
                id
            } else if let Some(rest) = route.strip_prefix("/api/projects/") {
                rest.strip_suffix("/conversation-count").unwrap_or(rest)
            } else if let Some(rest) = route.strip_prefix("/api/conversations/") {
                rest.strip_suffix("/summary")?
            } else {
                let rest = route.strip_prefix("/api/attachments/")?;
                rest.strip_suffix("/thumbnail").unwrap_or(rest)
            };
            if id.len() != 36 || Uuid::parse_str(id).is_err() {
                return None;
            }
        }
    }
    let mut builder = Request::get(path);
    if let Some(value) = range {
        if value.contains(',') || http_range_header::parse_range_header(value).is_err() {
            return None;
        }
        builder = builder.header(header::RANGE, value);
    }
    builder.body(Body::empty()).ok()
}

// Leave duplicate fields, types, limits and cursor/project binding to Query and PageRequest.
fn page_query(query: &str) -> bool {
    query.split('&').all(|pair| {
        let Some((key, value)) = pair.split_once('=') else { return false };
        matches!(key, "project" | "cursor" | "limit")
            && value.bytes().all(|b| b.is_ascii_alphanumeric() || matches!(b, b'-' | b'_'))
    })
}

#[cfg(test)]
pub(super) mod tests {
    use super::*;
    use crate::{connect::activation::Path, test_app::TestApp};

    #[test]
    fn only_local_reads_and_one_range_header() {
        let id = Uuid::new_v4();
        for path in [
            format!("/api/files/{id}"),
            format!("/api/attachments/{id}"),
            format!("/api/attachments/{id}/thumbnail"),
            format!("/api/conversations/page?project={id}&limit=2&cursor=a_B-1"),
        ] {
            let req = request(&path, None).unwrap();
            assert_eq!(req.method(), "GET");
            assert_eq!(req.uri().to_string(), path);
            assert!(req.headers().is_empty());
        }
        let path = format!("/api/attachments/{id}");
        let req = request(&path, Some("bytes=-2")).unwrap();
        assert_eq!(req.headers().len(), 1);
        assert_eq!(req.headers()[header::RANGE], "bytes=-2");
        for range in ["bytes=0-\r\nAuthorization: injected", "bytes=0-1,3-4", "Host: example.invalid"] {
            assert!(request(&path, Some(range)).is_none());
        }
    }

    #[test]
    fn rejects_ambiguous_targets_and_identity_overrides() {
        for path in [
            "https://example.invalid/api/me",
            "//example.invalid/api/me",
            "/api/me#fragment",
            "/api/me?token=x",
            "/api/me\r\nHost: example.invalid",
            "/api/%256de",
            "/api/conversations/../me",
            "/api/conversations/page?limit=2&access_token=x",
            "/api/conversations/page?owner=x",
            "/api/conversations/page?cursor=a%2526token%253Dx",
            "/api/admin/users",
            "/api/connect/notifications",
            "/api/envs/host/home",
            "/api/status?owner=other",
            "/api/projects?project=other",
            "/api/projects?owner=x",
            "/api/projects/invalid/conversation-count",
            "/api/conversations/not-an-id/summary",
            "/api/files/retention",
            "/api/attachments/not-a-uuid/thumbnail",
        ] {
            assert!(request(path, None).is_none(), "{path}");
        }
    }

    pub(in crate::connect::activation) async fn fixture() -> anyhow::Result<(TestApp, Active)> {
        let app = TestApp::on_disk(None).await?;
        let root = app.root.clone();
        let owner = Uuid::new_v4();
        sqlx::query(
            "INSERT INTO accounts(id,email,display_name,role,status)
             VALUES ($1,'read@example.invalid','Read','user','active')",
        )
        .bind(owner.to_string())
        .execute(&root.store.db.pool)
        .await?;
        let store = root.store.scoped(owner);
        let (session, _) = store.create_session("read", None).await?;
        let fingerprint = "A".repeat(43);
        assert!(store.register_connect_device(session.id, &fingerprint, false, false).await?);
        let scope = root.for_owner(owner);
        let active = Active {
            root,
            changes: scope.store.revocations.subscribe(),
            account_changes: scope.active.subscribe(),
            scope,
            session,
            fingerprint,
            path: Path::Direct,
        };
        Ok((app, active))
    }

    #[tokio::test]
    async fn scoped_handlers_preserve_validation_streams_and_revocation() -> anyhow::Result<()> {
        let (_app, active) = fixture().await?;
        let store = &active.scope.store;
        for path in [
            "/api/me",
            "/api/status",
            "/api/envs",
            "/api/projects",
            "/api/projects?limit=100",
            "/api/conversations",
            "/api/conversations/page?limit=1",
        ] {
            assert_eq!(active.read(path, None).await.status(), 200, "{path}");
        }
        let cap = active.read("/api/connect/push-capability", None).await;
        assert_eq!(cap.status(), 200);
        let body = axum::body::to_bytes(cap.into_body(), 128).await?;
        assert_eq!(
            serde_json::from_slice::<serde_json::Value>(&body)?,
            serde_json::json!({"available":false,"enabled":false})
        );
        assert_eq!(active.read("/api/connect/push-capability?owner=other", None).await.status(), 400);
        let missing = Uuid::new_v4();
        for path in [format!("/api/projects/{missing}"), format!("/api/conversations/{missing}/summary")] {
            assert_eq!(active.read(&path, None).await.status(), 404, "{path}");
        }
        let count = format!("/api/projects/{missing}/conversation-count");
        assert_eq!(active.read(&count, None).await.status(), 200);
        for query in ["limit=201", "limit=1&limit=2", "cursor=bad", "project=bad"] {
            let path = format!("/api/conversations/page?{query}");
            assert_eq!(active.read(&path, None).await.status(), 400, "{query}");
        }
        let file = active.scope.attachments.upload("read.txt", b"abcdef".to_vec()).await?;
        let path = format!("/api/attachments/{}", file.id);
        let response = active.read(&path, Some("bytes=1-3")).await;
        assert_eq!(response.status(), 206);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "application/octet-stream");
        assert_eq!(response.headers()[header::CONTENT_LENGTH], "3");
        assert_eq!(response.headers()[header::CONTENT_RANGE], "bytes 1-3/6");
        assert_eq!(axum::body::to_bytes(response.into_body(), 3).await?, "bcd");
        let invalid = active.read(&path, Some("bytes=10-")).await;
        assert_eq!(invalid.status(), 416);
        assert_eq!(invalid.headers()[header::CONTENT_RANGE], "bytes */6");
        sqlx::query("DELETE FROM connect_devices WHERE session_id=$1")
            .bind(active.session.id.to_string())
            .execute(&store.db.pool)
            .await?;
        assert_eq!(active.read(&path, None).await.status(), 401);
        Ok(())
    }
}
