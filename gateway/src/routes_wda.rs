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
const MAX_HANDOFF_RETRIES: usize = 2;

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

async fn wait_for_bridge_until(
    state: &AppState,
    deadline: tokio::time::Instant,
    skip_session_id: Option<u64>,
) -> Option<(u64, tokio::sync::mpsc::Sender<SocketCommand>)> {
    let pick = |guard: &Option<crate::state::ActiveBridge>| {
        guard.as_ref().and_then(|b| {
            if skip_session_id == Some(b.session_id) {
                None
            } else {
                Some((b.session_id, b.tx.clone()))
            }
        })
    };
    if let Some(found) = pick(&*state.bridge.read().await) {
        return Some(found);
    }
    let now = tokio::time::Instant::now();
    if now >= deadline {
        return None;
    }
    loop {
        let notified = state.bridge_notify.notified();
        tokio::pin!(notified);
        notified.as_mut().enable();
        if let Some(found) = pick(&*state.bridge.read().await) {
            return Some(found);
        }
        if tokio::time::timeout_at(deadline, notified).await.is_err() {
            return pick(&*state.bridge.read().await);
        }
    }
}

fn infer_action(path: &str) -> Option<&'static str> {
    let path = path.trim_end_matches('/');
    if path.ends_with("/status") || path.ends_with("/window/size") {
        return None;
    }
    if path.ends_with("/apps/launch") || path.ends_with("/apps/activate") {
        return Some("launch");
    }
    path.rsplit('/').find_map(|segment| match segment {
        "screenshot" | "screenshot.jpg" => Some("screenshot"),
        "source" | "elements" | "screen" => Some("source"),
        "tap" | "actions" | "batch" => Some("tap"),
        "drag" | "dragfromtoforduration" => Some("swipe"),
        "keys" => Some("type"),
        "homescreen" | "pressButton" => Some("home"),
        _ => None,
    })
}

async fn proxy_wda(State(state): State<Arc<AppState>>, req: Request) -> Response {
    let handoff_deadline = tokio::time::Instant::now() + state.config.wda_hold;
    let Some(first_bridge) = wait_for_bridge_until(&state, handoff_deadline, None).await else {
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

    let req_deadline = tokio::time::Instant::now() + state.config.wda_timeout;
    let mut current = first_bridge;
    let mut counted = false;
    let mut retries_left = if state.config.wda_hold.is_zero() {
        0
    } else {
        MAX_HANDOFF_RETRIES
    };

    let action_seq = match infer_action(parts.uri.path()) {
        Some(verb) => Some(
            state
                .set_agent_state("acting", "", verb, "", Some(20))
                .await
                .seq,
        ),
        None => None,
    };

    let resp = loop {
        let (session_id, tx) = current;
        let id = state.alloc_req_id();
        let (resp_tx, resp_rx) = oneshot::channel();
        state.pending.lock().await.insert(id.clone(), resp_tx);

        let msg = GatewayToPhone::HttpReq {
            id: id.clone(),
            method: method.clone(),
            path: path.clone(),
            headers: headers_out.clone(),
            body_b64: body_b64.clone(),
        };
        if tx.send(SocketCommand::Send(msg)).await.is_err() {
            state.pending.lock().await.remove(&id);
            if retries_left > 0 {
                retries_left -= 1;
                if let Some(next) =
                    wait_for_bridge_until(&state, handoff_deadline, Some(session_id)).await
                {
                    current = next;
                    continue;
                }
            }
            return (
                StatusCode::SERVICE_UNAVAILABLE,
                axum::Json(serde_json::json!({ "error": "Phone bridge disconnected" })),
            )
                .into_response();
        }

        if !counted {
            counted = true;
            state.http_proxied.fetch_add(1, Ordering::Relaxed);
        }

        match tokio::time::timeout_at(req_deadline, resp_rx).await {
            Ok(Ok(r)) => break r,
            Ok(Err(_)) => {
                // Bridge closed or was replaced during a Wi-Fi <-> 5G handoff.
                // Hold briefly for the replacement session and transparently retry.
                if retries_left > 0 {
                    retries_left -= 1;
                    let wait_until = handoff_deadline.min(req_deadline);
                    if let Some(next) =
                        wait_for_bridge_until(&state, wait_until, Some(session_id)).await
                    {
                        current = next;
                        continue;
                    }
                }
                return (
                    StatusCode::BAD_GATEWAY,
                    axum::Json(
                        serde_json::json!({ "error": "Phone bridge closed before responding" }),
                    ),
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
        }
    };

    if let Some(seq) = action_seq {
        state.finish_agent_action(seq).await;
    }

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

#[cfg(test)]
mod tests {
    use super::infer_action;

    #[test]
    fn recognizes_wda_actions_and_skips_polling() {
        for (path, action) in [
            ("/screenshot", "screenshot"),
            ("/screenshot.jpg", "screenshot"),
            ("/source", "source"),
            ("/elements", "source"),
            ("/wda/screen", "source"),
            ("/wda/tap/0", "tap"),
            ("/wda/batch", "tap"),
            ("/actions", "tap"),
            ("/wda/drag", "swipe"),
            ("/wda/dragfromtoforduration", "swipe"),
            ("/wda/keys", "type"),
            ("/wda/apps/launch", "launch"),
            ("/wda/apps/activate", "launch"),
            ("/wda/homescreen", "home"),
            ("/wda/pressButton", "home"),
        ] {
            assert_eq!(infer_action(path), Some(action));
            assert_eq!(infer_action(&format!("/session/1{path}/")), Some(action));
        }
        for path in ["/status", "/session/1/window/size", "/unknown", "/tapOther"] {
            assert_eq!(infer_action(path), None);
        }
    }
}
