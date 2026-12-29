use std::convert::Infallible;
use std::sync::Arc;
use std::time::Duration;

use axum::body::Body;
use axum::extract::{Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::sse::{Event, KeepAlive, Sse};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use futures_util::stream::Stream;
use serde::Deserialize;
use tokio::sync::broadcast::error::RecvError;
use tokio::sync::oneshot;

use base64::engine::general_purpose::STANDARD as BASE64_STD;
use base64::Engine as _;

use crate::protocol::GatewayToPhone;
use crate::state::{AppState, SocketCommand};

pub fn router(state: Arc<AppState>) -> Router {
    Router::new()
        .route("/status", get(status))
        .route("/agent-state", get(agent_state).post(update_agent_state))
        .route("/heal", post(heal))
        .route("/stop", post(stop))
        .route("/frame", get(latest_frame))
        .route("/frame.jpg", get(latest_frame))
        .route("/stream.mjpg", get(stream_mjpg))
        .route("/view", get(view_page))
        .route("/syslog", get(syslog_handler))
        .route("/syslog/stream", get(syslog_sse))
        .with_state(state)
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
struct AgentUpdate {
    state: String,
    #[serde(default)]
    summary: String,
    #[serde(default)]
    action: String,
    #[serde(default)]
    target_app: String,
}

async fn agent_state(State(app): State<Arc<AppState>>) -> impl IntoResponse {
    Json(app.agent_snapshot().await)
}

async fn update_agent_state(
    State(app): State<Arc<AppState>>,
    Json(update): Json<AgentUpdate>,
) -> Response {
    let decay = match update.state.as_str() {
        "cooking" => Some(45),
        "acting" => Some(20),
        "needs_user" | "done" | "idle" => None,
        _ => return (StatusCode::BAD_REQUEST, "invalid agent state").into_response(),
    };
    let snapshot = app
        .set_agent_state(
            &update.state,
            &update.summary,
            &update.action,
            &update.target_app,
            decay,
        )
        .await;
    Json(snapshot).into_response()
}

async fn status(State(state): State<Arc<AppState>>) -> Response {
    let mut builder = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "application/json");
    if let Some(rtt) = state.get_rtt_ms() {
        builder = builder.header("X-Bridge-RTT-Ms", rtt.to_string());
    }
    let body = serde_json::to_vec(&state.status_json().await).unwrap_or_else(|_| b"{}".to_vec());
    builder
        .body(Body::from(body))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

async fn stop(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let sent = state.stop_active_bridge().await;
    Json(serde_json::json!({ "ok": true, "stopSent": sent }))
}

#[derive(Deserialize, Default)]
struct HealQuery {
    interactive: Option<u8>,
}

fn heal_timeout(interactive: bool) -> Duration {
    if interactive {
        Duration::from_secs(65)
    } else {
        Duration::from_secs(15)
    }
}

fn is_heal_verified_ok(status: u16, decoded: &serde_json::Value) -> bool {
    if status >= 400 {
        return false;
    }
    let payload = decoded.get("value").unwrap_or(decoded);
    let healed = payload
        .get("healed")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    let authorized = payload
        .get("authorized")
        .and_then(|v| v.as_bool())
        .unwrap_or(false);
    healed && authorized
}

async fn heal(State(state): State<Arc<AppState>>, Query(q): Query<HealQuery>) -> Response {
    let interactive = q.interactive == Some(1);
    let bridge = state
        .bridge
        .read()
        .await
        .as_ref()
        .map(|b| (b.session_id, b.tx.clone()));
    let Some((session_id, tx)) = bridge else {
        return (
            StatusCode::SERVICE_UNAVAILABLE,
            Json(serde_json::json!({
                "ok": false,
                "error": "No phone bridge connected",
                "status": state.status_json().await,
            })),
        )
            .into_response();
    };

    let req_id = state.alloc_req_id();
    let (resp_tx, resp_rx) = oneshot::channel();
    state.pending.lock().await.insert(req_id.clone(), resp_tx);
    let path = if interactive {
        "/wda/heal?interactive=1".to_string()
    } else {
        "/wda/heal".to_string()
    };
    let cmd = SocketCommand::Send(GatewayToPhone::HttpReq {
        id: req_id.clone(),
        method: "POST".to_string(),
        path,
        headers: vec![("content-type".to_string(), "application/json".to_string())],
        body_b64: BASE64_STD.encode(b"{}"),
    });
    if tx.send(cmd).await.is_err() {
        state.pending.lock().await.remove(&req_id);
        return (
            StatusCode::BAD_GATEWAY,
            Json(serde_json::json!({
                "ok": false,
                "error": "Phone bridge disconnected during heal",
                "status": state.status_json().await,
            })),
        )
            .into_response();
    }

    match tokio::time::timeout(heal_timeout(interactive), resp_rx).await {
        Ok(Ok(resp)) => {
            let decoded = BASE64_STD
                .decode(&resp.body_b64)
                .ok()
                .and_then(|b| serde_json::from_slice::<serde_json::Value>(&b).ok())
                .unwrap_or(serde_json::Value::Null);
            let healed_ok = is_heal_verified_ok(resp.status, &decoded);
            if healed_ok {
                state.mark_wda_healed(session_id).await;
            }
            (
                StatusCode::OK,
                Json(serde_json::json!({
                    "ok": resp.status < 400 && healed_ok,
                    "httpStatus": resp.status,
                    "interactive": interactive,
                    "heal": decoded,
                    "status": state.status_json().await,
                })),
            )
                .into_response()
        }
        Ok(Err(_)) => {
            state.pending.lock().await.remove(&req_id);
            (
                StatusCode::BAD_GATEWAY,
                Json(serde_json::json!({
                    "ok": false,
                    "error": "Phone bridge closed before heal responded",
                    "status": state.status_json().await,
                })),
            )
                .into_response()
        }
        Err(_) => {
            state.pending.lock().await.remove(&req_id);
            (
                StatusCode::GATEWAY_TIMEOUT,
                Json(serde_json::json!({
                    "ok": false,
                    "error": "Timed out waiting for phone heal",
                    "status": state.status_json().await,
                })),
            )
                .into_response()
        }
    }
}

async fn latest_frame(State(state): State<Arc<AppState>>) -> Response {
    let snap = state.latest_frame.read().await.clone();
    let Some(f) = snap else {
        return StatusCode::NO_CONTENT.into_response();
    };
    let mut builder = Response::builder()
        .status(StatusCode::OK)
        .header(header::CONTENT_TYPE, "image/jpeg")
        .header(header::CACHE_CONTROL, "no-store")
        .header("X-Frame-Width", f.width.to_string())
        .header("X-Frame-Height", f.height.to_string())
        .header("X-Frame-Ts-Ms", f.ts_ms.to_string())
        .header("X-Frame-Seq", f.seq.to_string());
    if let Some(rtt) = state.get_rtt_ms() {
        builder = builder.header("X-Bridge-RTT-Ms", rtt.to_string());
    }
    if f.kind != 1 {
        builder = builder.header("X-Frame-Kind", f.kind.to_string());
    }
    builder
        .body(Body::from(f.bytes.as_ref().clone()))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

async fn stream_mjpg(State(state): State<Arc<AppState>>) -> Response {
    let initial = state.latest_frame.read().await.clone();
    let rx = state.frame_tx.subscribe();

    let stream = futures_util::stream::unfold(
        (rx, initial),
        |(mut rx, mut init)| async move {
            let frame = loop {
                let candidate = if let Some(f) = init.take() {
                    f
                } else {
                    match rx.recv().await {
                        Ok(f) => f,
                        Err(RecvError::Lagged(_)) => continue,
                        Err(RecvError::Closed) => return None,
                    }
                };
                if candidate.kind == 1 && !candidate.bytes.is_empty() {
                    break candidate;
                }
            };
            let mut chunk = Vec::with_capacity(frame.bytes.len() + 96);
            let hdr = format!(
                "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
                frame.bytes.len()
            );
            chunk.extend_from_slice(hdr.as_bytes());
            chunk.extend_from_slice(&frame.bytes);
            chunk.extend_from_slice(b"\r\n");
            Some((Ok::<_, Infallible>(axum::body::Bytes::from(chunk)), (rx, None)))
        },
    );

    Response::builder()
        .status(StatusCode::OK)
        .header(
            header::CONTENT_TYPE,
            "multipart/x-mixed-replace; boundary=frame",
        )
        .header(header::CACHE_CONTROL, "no-store")
        .body(Body::from_stream(stream))
        .unwrap_or_else(|_| StatusCode::INTERNAL_SERVER_ERROR.into_response())
}

#[derive(Deserialize)]
struct SyslogQuery {
    tail: Option<usize>,
    stream: Option<u8>,
}

async fn syslog_handler(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<SyslogQuery>,
) -> Response {
    let wants_sse = q.stream == Some(1)
        || headers
            .get(header::ACCEPT)
            .and_then(|v| v.to_str().ok())
            .map(|s| s.contains("text/event-stream"))
            .unwrap_or(false);
    if wants_sse {
        return make_syslog_sse(state).into_response();
    }
    let lines: Vec<String> = {
        let ring = state.syslog.read().await;
        let n = q.tail.unwrap_or(ring.len()).min(ring.len());
        ring.iter().skip(ring.len() - n).cloned().collect()
    };
    let total = state.syslog_total.load(std::sync::atomic::Ordering::Relaxed);
    Json(serde_json::json!({
        "total": total,
        "count": lines.len(),
        "lines": lines,
    }))
    .into_response()
}

async fn syslog_sse(State(state): State<Arc<AppState>>) -> Sse<impl Stream<Item = Result<Event, Infallible>>> {
    make_syslog_sse(state)
}

fn make_syslog_sse(state: Arc<AppState>) -> Sse<impl Stream<Item = Result<Event, Infallible>>> {
    let rx = state.syslog_tx.subscribe();
    let stream = tokio_stream::wrappers::BroadcastStream::new(rx);
    let mapped = futures_util::StreamExt::filter_map(stream, |res| async move {
        match res {
            Ok(line) => Some(Ok(Event::default().data(line))),
            Err(_) => None,
        }
    });
    Sse::new(mapped).keep_alive(
        KeepAlive::new()
            .interval(Duration::from_secs(15))
            .text("ping"),
    )
}

async fn view_page() -> Html<&'static str> {
    Html(VIEW_HTML)
}

const VIEW_HTML: &str = r##"<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1">
<title>T3 Phone Bridge</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0; height: 100vh; display: flex; flex-direction: column;
    background: #0a0c0f; color: #e8edf2; font: 13px/1.4 -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
  }
  header {
    display: flex; align-items: center; justify-content: space-between;
    padding: 10px 14px; border-bottom: 1px solid #1e242c; background: #10141a;
  }
  .left { display: flex; align-items: center; gap: 8px; }
  .dot { width: 8px; height: 8px; border-radius: 50%; background: #5a6674; }
  .dot.live { background: #34d399; }
  button {
    padding: 6px 12px; border: 1px solid #2b3440; border-radius: 8px;
    background: #1a2029; color: #e8edf2; font: 500 12px/1 system-ui, sans-serif; cursor: pointer;
  }
  button.stop { border-color: #6b2424; color: #fca5a5; }
  main { flex: 1; display: grid; grid-template-columns: 1fr; overflow: hidden; }
  main.with-log { grid-template-columns: minmax(280px, 1fr) 420px; }
  .stage { display: flex; align-items: center; justify-content: center; overflow: hidden; padding: 12px; }
  .stage img { max-height: 100%; max-width: 100%; border-radius: 18px; background: #000; }
  pre {
    margin: 0; padding: 10px 12px; overflow: auto; border-left: 1px solid #1e242c;
    background: #0d1014; color: #9fb0c0; font: 11px/1.45 ui-monospace, SFMono-Regular, monospace;
    white-space: pre-wrap; word-break: break-word;
  }
  .hidden { display: none; }
</style>
</head>
<body>
<header>
  <div class="left">
    <span id="dot" class="dot"></span>
    <span id="label">Waiting</span>
  </div>
  <div class="left">
    <button id="logBtn">Syslog</button>
    <button id="stopBtn" class="stop">Stop</button>
  </div>
</header>
<main id="main">
  <div class="stage"><img id="screen" src="/stream.mjpg" alt=""></div>
  <pre id="log" class="hidden"></pre>
</main>
<script>
const dot = document.getElementById("dot");
const label = document.getElementById("label");
const logEl = document.getElementById("log");
const mainEl = document.getElementById("main");
let es = null;

async function poll() {
  try {
    const r = await fetch("/status");
    const s = await r.json();
    dot.classList.toggle("live", !!s.bridgeConnected);
    label.textContent = s.bridgeConnected ? (s.device || "Live") : "Waiting";
  } catch {}
}
setInterval(poll, 1500);
poll();

document.getElementById("stopBtn").onclick = async () => {
  await fetch("/stop", { method: "POST" });
  poll();
};

document.getElementById("logBtn").onclick = () => {
  const show = logEl.classList.toggle("hidden");
  mainEl.classList.toggle("with-log", !show);
  if (!show && !es) {
    es = new EventSource("/syslog/stream");
    es.onmessage = (ev) => {
      logEl.textContent += ev.data + "\n";
      if (logEl.textContent.length > 80000) logEl.textContent = logEl.textContent.slice(-60000);
      logEl.scrollTop = logEl.scrollHeight;
    };
  }
};
</script>
</body>
</html>
"##;

#[cfg(test)]
mod tests {
    use super::{heal_timeout, is_heal_verified_ok};
    use serde_json::json;
    use std::time::Duration;

    #[test]
    fn heal_verification_requires_http_ok_healed_and_authorized() {
        // 200 + healed + authorized (WDA envelope and flat JSON)
        assert!(is_heal_verified_ok(
            200,
            &json!({"value": {"healed": true, "authorized": true}})
        ));
        assert!(is_heal_verified_ok(
            200,
            &json!({"healed": true, "authorized": true})
        ));

        // 503 unauthorized -> false
        assert!(!is_heal_verified_ok(
            503,
            &json!({"healed": false, "authorized": false, "error": "LAErrorNotInteractive"})
        ));
        assert!(!is_heal_verified_ok(
            503,
            &json!({"value": {"healed": true, "authorized": true}})
        ));

        // 200 with authorized: false -> MUST be false (never lie!)
        assert!(!is_heal_verified_ok(
            200,
            &json!({"value": {"healed": true, "authorized": false}})
        ));
        assert!(!is_heal_verified_ok(
            200,
            &json!({"healed": true, "authorized": false})
        ));

        // 200 with missing fields or null -> false
        assert!(!is_heal_verified_ok(200, &json!({"value": {"healed": true}})));
        assert!(!is_heal_verified_ok(200, &serde_json::Value::Null));
    }

    #[test]
    fn heal_timeout_supports_interactive_and_default_modes() {
        assert_eq!(heal_timeout(false), Duration::from_secs(15));
        assert_eq!(heal_timeout(true), Duration::from_secs(65));
    }
}
