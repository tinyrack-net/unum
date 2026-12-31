//! No caller-supplied method, URI, headers, extensions or body. This router
//! is never mounted on the public service or connected to a network socket.
use super::{Active, Failure};
use crate::api;
use axum::{
    Router,
    body::Body,
    extract::Request,
    handler::Handler,
    http::StatusCode,
    response::{IntoResponse, Response},
    routing::get_service,
};

impl Active {
    pub(in crate::connect) async fn get_me(&self) -> Response {
        match self.permitted().await {
            Ok(true) => {}
            Ok(false) | Err(Failure::Denied) => return StatusCode::UNAUTHORIZED.into_response(),
            Err(_) => return StatusCode::SERVICE_UNAVAILABLE.into_response(),
        }
        let scope = match api::authenticated_scope(&self.root, &self.session) {
            Ok(scope) => scope,
            Err(error) => return error.into_response(),
        };
        let req = Request::builder()
            .method("GET")
            .uri("/api/me")
            .extension(scope)
            .extension(self.session.clone())
            .body(Body::empty())
            .expect("static account request");
        let accounts = Router::new().nest("/api", api::accounts::routes());
        get_service(accounts).call(req, ()).await
    }
}
