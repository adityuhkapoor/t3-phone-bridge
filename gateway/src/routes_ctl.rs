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

use crate::state::AppState;

pub fn router(state: Arc<AppState>) -> Router {
    Router::new()
        .route("/status", get(status))
        .route("/stop", post(stop))
        .route("/frame.jpg", get(latest_frame))
        .route("/stream.mjpg", get(stream_mjpg))
        .route("/view", get(view_page))
        .route("/syslog", get(syslog_handler))
        .route("/syslog/stream", get(syslog_sse))
        .with_state(state)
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
        (rx, initial, true),
        |(mut rx, init, first)| async move {
            let frame = if first {
                if let Some(f) = init {
                    f
                } else {
                    loop {
                        match rx.recv().await {
                            Ok(f) => break f,
                            Err(RecvError::Lagged(_)) => continue,
                            Err(RecvError::Closed) => return None,
                        }
                    }
                }
            } else {
                loop {
                    match rx.recv().await {
                        Ok(f) => break f,
                        Err(RecvError::Lagged(_)) => continue,
                        Err(RecvError::Closed) => return None,
                    }
                }
            };
            if frame.kind != 1 {
                return Some((Ok::<_, Infallible>(axum::body::Bytes::new()), (rx, None, false)));
            }
            let mut chunk = Vec::with_capacity(frame.bytes.len() + 96);
            let hdr = format!(
                "--frame\r\nContent-Type: image/jpeg\r\nContent-Length: {}\r\n\r\n",
                frame.bytes.len()
            );
            chunk.extend_from_slice(hdr.as_bytes());
            chunk.extend_from_slice(&frame.bytes);
            chunk.extend_from_slice(b"\r\n");
            Some((Ok::<_, Infallible>(axum::body::Bytes::from(chunk)), (rx, None, false)))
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
