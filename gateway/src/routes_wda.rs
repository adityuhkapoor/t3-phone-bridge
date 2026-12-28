use std::sync::atomic::Ordering;
use std::sync::Arc;

use axum::body::Body;
use axum::extract::{Request, State};
use axum::http::{header, HeaderName, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::Router;
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use base64::Engine as _;
use tokio::sync::oneshot;

use crate::protocol::GatewayToPhone;
use crate::state::{AppState, SocketCommand};

const MAX_PROXY_BODY: usize = 8 * 1024 * 1024;

pub fn router(state: Arc<AppState>) -> Router {
    Router::new().fallback(proxy_wda).with_state(state)
}

fn is_hop_by_hop(name: &str) -> bool {
    matches!(
        name.to_ascii_lowercase().as_str(),
        "connection"
            | "keep-alive"
            | "proxy-authenticate"
            | "proxy-authorization"
            | "te"
            | "trailers"
            | "transfer-encoding"
            | "upgrade"
            | "host"
            | "content-length"
    )
}

async fn wait_for_bridge(state: &AppState) -> Option<tokio::sync::mpsc::Sender<SocketCommand>> {
    if let Some(b) = state.bridge.read().await.as_ref() {
        return Some(b.tx.clone());
    }
    if state.config.wda_hold.is_zero() {
        return None;
    }
    let deadline = tokio::time::Instant::now() + state.config.wda_hold;
    loop {
        let notified = state.bridge_notify.notified();
        if let Some(b) = state.bridge.read().await.as_ref() {
            return Some(b.tx.clone());
        }
        if tokio::time::timeout_at(deadline, notified).await.is_err() {
            return state.bridge.read().await.as_ref().map(|b| b.tx.clone());
        }
    }
}

async fn proxy_wda(State(state): State<Arc<AppState>>, req: Request) -> Response {
    let Some(tx) = wait_for_bridge(&state).await else {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            axum::Json(serde_json::json!({ "error": "No phone bridge connected" })),
        )
            .into_response();
    };

    let (parts, body) = req.into_parts();
    let method = parts.method.as_str().to_string();
    let path = parts
        .uri
        .path_and_query()
        .map(|pq| pq.as_str().to_string())
        .unwrap_or_else(|| "/".to_string());

    let mut headers_out = Vec::new();
    for (k, v) in parts.headers.iter() {
        let name = k.as_str();
        if is_hop_by_hop(name) {
            continue;
        }
        if let Ok(val) = v.to_str() {
            headers_out.push((name.to_string(), val.to_string()));
        }
    }

    let body_bytes = match axum::body::to_bytes(body, MAX_PROXY_BODY).await {
        Ok(b) => b,
        Err(_) => {
            return (
                StatusCode::PAYLOAD_TOO_LARGE,
                axum::Json(serde_json::json!({ "error": "Request body too large" })),
            )
                .into_response();
        }
    };
    let body_b64 = if body_bytes.is_empty() {
        String::new()
    } else {
        BASE64_STD.encode(&body_bytes)
    };

    let id = state.alloc_req_id();
    let (resp_tx, resp_rx) = oneshot::channel();
    state.pending.lock().await.insert(id.clone(), resp_tx);

    let msg = GatewayToPhone::HttpReq {
        id: id.clone(),
        method,
        path,
        headers: headers_out,
        body_b64,
    };
    if tx.send(SocketCommand::Send(msg)).await.is_err() {
        state.pending.lock().await.remove(&id);
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            axum::Json(serde_json::json!({ "error": "Phone bridge disconnected" })),
        )
            .into_response();
    }

    state.http_proxied.fetch_add(1, Ordering::Relaxed);

    let resp = match tokio::time::timeout(state.config.wda_timeout, resp_rx).await {
        Ok(Ok(r)) => r,
        Ok(Err(_)) => {
            return (
                StatusCode::BAD_GATEWAY,
                axum::Json(serde_json::json!({ "error": "Phone bridge closed before responding" })),
            )
                .into_response();
        }
        Err(_) => {
            state.pending.lock().await.remove(&id);
            return (
                StatusCode::GATEWAY_TIMEOUT,
                axum::Json(serde_json::json!({ "error": "WDA proxy request timed out" })),
            )
                .into_response();
        }
    };

    let decoded_body = if resp.body_b64.is_empty() {
        Vec::new()
    } else {
        match BASE64_STD.decode(&resp.body_b64) {
            Ok(b) => b,
            Err(_) => {
                return (
                    StatusCode::BAD_GATEWAY,
                    axum::Json(serde_json::json!({ "error": "Invalid base64 body from phone" })),
                )
                    .into_response();
            }
        }
    };

    let status = StatusCode::from_u16(resp.status).unwrap_or(StatusCode::BAD_GATEWAY);
    let mut builder = Response::builder().status(status);
    let mut has_ct = false;
    for (k, v) in resp.headers {
        if is_hop_by_hop(&k) {
            continue;
        }
        if k.eq_ignore_ascii_case("content-type") {
            has_ct = true;
        }
        if let (Ok(hn), Ok(hv)) = (
            HeaderName::from_bytes(k.as_bytes()),
            HeaderValue::from_str(&v),
        ) {
            builder = builder.header(hn, hv);
        }
    }
    if !has_ct && !decoded_body.is_empty() {
        builder = builder.header(header::CONTENT_TYPE, "application/json");
    }

    builder
        .body(Body::from(decoded_body))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}
