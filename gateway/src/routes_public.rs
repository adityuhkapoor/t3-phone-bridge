use std::sync::Arc;

use axum::extract::ws::{CloseFrame, Message, WebSocket, WebSocketUpgrade};
use axum::extract::{Query, State};
use axum::http::{header, HeaderMap, StatusCode};
use axum::response::{Html, IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use futures_util::{SinkExt, StreamExt};
use serde::Deserialize;
use std::time::{Duration, Instant};
use tokio::sync::mpsc;

use crate::auth::{build_redirect_url, percent_encode_query, sanitize_redirect, ChallengeKind};
use crate::protocol::{
    BinaryFrameHeader, GatewayToPhone, HttpRespData, PhoneToGateway, FRAME_KIND_H264,
    FRAME_KIND_JPEG,
};
use crate::state::{unix_ms, AppState, SocketCommand};

const WS_PING_INTERVAL: Duration = Duration::from_secs(10);
const WS_DEAD_TIMEOUT: Duration = Duration::from_secs(30);

pub fn router(state: Arc<AppState>) -> Router {
    Router::new()
        .route("/healthz", get(healthz))
        .route("/auth/passkey", get(passkey_page))
        .route("/auth/status", get(auth_status))
        .route("/auth/setup", get(auth_setup))
        .route("/auth/refresh", post(auth_refresh))
        .route("/auth/register/start", post(register_start))
        .route("/auth/register/finish", post(register_finish))
        .route("/auth/login/start", post(login_start))
        .route("/auth/login/finish", post(login_finish))
        .route("/auth/pin", post(pin_login))
        .route("/ws/bridge", get(ws_bridge))
        .with_state(state)
}

async fn auth_setup(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let setup_url = format!(
        "t3bridge://config?url={}&name={}",
        percent_encode_query(&state.config.public_url),
        percent_encode_query(&state.config.rp_id)
    );
    Json(serde_json::json!({
        "publicUrl": state.config.public_url,
        "wssUrl": state.config.gateway_wss_url,
        "rpId": state.config.rp_id,
        "setupUrl": setup_url,
    }))
}

async fn auth_refresh(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<WsQuery>,
) -> Response {
    let Some(token) = extract_ws_token(&headers, &q) else {
        return (
            StatusCode::UNAUTHORIZED,
            Json(serde_json::json!({ "ok": false, "error": "missing bearer token" })),
        )
            .into_response();
    };
    let claims = match state.auth.verify_jwt(&token) {
        Ok(c) => c,
        Err(err) => {
            return (
                StatusCode::UNAUTHORIZED,
                Json(serde_json::json!({ "ok": false, "error": err })),
            )
                .into_response();
        }
    };
    match state.auth.mint_jwt(&claims.sub) {
        Ok(jwt) => Json(serde_json::json!({
            "ok": true,
            "jwt": jwt,
            "expiresInSec": state.config.jwt_ttl_sec,
        }))
        .into_response(),
        Err(err) => (
            StatusCode::INTERNAL_SERVER_ERROR,
            Json(serde_json::json!({ "ok": false, "error": err })),
        )
            .into_response(),
    }
}

async fn healthz() -> impl IntoResponse {
    Json(serde_json::json!({ "ok": true }))
}

async fn auth_status(State(state): State<Arc<AppState>>) -> impl IntoResponse {
    let count = state.auth.passkey_count().await;
    Json(serde_json::json!({
        "passkeysRegistered": count,
        "rpId": state.auth.rp_id(),
        "devPinEnabled": state.auth.dev_pin_enabled(),
    }))
}

#[derive(Deserialize)]
struct PasskeyPageQuery {
    redirect: Option<String>,
}

async fn passkey_page(
    State(state): State<Arc<AppState>>,
    Query(q): Query<PasskeyPageQuery>,
) -> Html<String> {
    let redirect = sanitize_redirect(q.redirect.as_deref());
    let count = state.auth.passkey_count().await;
    let dev_pin = state.auth.dev_pin_enabled();
    let html = PASSKEY_HTML
        .replace("__REDIRECT__", &html_escape_js(&redirect))
        .replace("__HAS_PASSKEY__", if count > 0 { "true" } else { "false" })
        .replace("__DEV_PIN__", if dev_pin { "true" } else { "false" });
    Html(html)
}

#[derive(Deserialize)]
struct RegisterStartReq {
    redirect: Option<String>,
    label: Option<String>,
    #[serde(rename = "enrollToken")]
    enroll_token: Option<String>,
}

async fn register_start(
    State(state): State<Arc<AppState>>,
    Json(req): Json<RegisterStartReq>,
) -> Response {
    if !state.auth.allow_registration(req.enroll_token.as_deref()).await {
        return (
            StatusCode::FORBIDDEN,
            Json(serde_json::json!({ "error": "Passkey already registered; enroll token required" })),
        )
            .into_response();
    }
    let redirect = sanitize_redirect(req.redirect.as_deref());
    let label = req.label.unwrap_or_else(|| "iPhone".into());
    let challenge = state
        .auth
        .issue_challenge(ChallengeKind::Register, redirect, label.clone())
        .await;
    let exclude = state.auth.list_credential_ids().await;
    Json(serde_json::json!({
        "challenge": challenge,
        "rp": { "id": state.auth.rp_id(), "name": "T3 Phone Bridge" },
        "user": { "id": "dDMtYnJpZGdlLW93bmVy", "name": label, "displayName": label },
        "pubKeyCredParams": [{ "type": "public-key", "alg": -7 }],
        "timeout": 60000,
        "attestation": "none",
        "authenticatorSelection": {
            "authenticatorAttachment": "platform",
            "residentKey": "required",
            "userVerification": "required"
        },
        "excludeCredentials": exclude.into_iter().map(|id| serde_json::json!({
            "type": "public-key",
            "id": id
        })).collect::<Vec<_>>(),
    }))
    .into_response()
}

#[derive(Deserialize)]
struct RegisterFinishReq {
    id: Option<String>,
    #[serde(rename = "clientDataJSON")]
    client_data_json: String,
    #[serde(rename = "attestationObject")]
    attestation_object: String,
    label: Option<String>,
}

async fn register_finish(
    State(state): State<Arc<AppState>>,
    Json(req): Json<RegisterFinishReq>,
) -> Response {
    match state
        .auth
        .finish_registration(
            &req.client_data_json,
            &req.attestation_object,
            req.id.as_deref().unwrap_or(""),
            req.label,
        )
        .await
    {
        Ok((jwt, redirect)) => {
            let redirect_url = build_redirect_url(&redirect, &jwt, &state.config.gateway_wss_url);
            Json(serde_json::json!({
                "ok": true,
                "jwt": jwt,
                "gateway": state.config.gateway_wss_url,
                "redirectUrl": redirect_url,
            }))
            .into_response()
        }
        Err(msg) => (
            StatusCode::BAD_REQUEST,
            Json(serde_json::json!({ "ok": false, "error": msg })),
        )
            .into_response(),
    }
}

#[derive(Deserialize)]
struct LoginStartReq {
    redirect: Option<String>,
}

async fn login_start(
    State(state): State<Arc<AppState>>,
    Json(req): Json<LoginStartReq>,
) -> Response {
    let allow = state.auth.list_credential_ids().await;
    if allow.is_empty() {
        return (
            StatusCode::BAD_REQUEST,
            Json(serde_json::json!({ "error": "No passkey registered yet" })),
        )
            .into_response();
    }
    let redirect = sanitize_redirect(req.redirect.as_deref());
    let challenge = state
        .auth
        .issue_challenge(ChallengeKind::Login, redirect, String::new())
        .await;
    Json(serde_json::json!({
        "challenge": challenge,
        "rpId": state.auth.rp_id(),
        "timeout": 60000,
        "userVerification": "required",
        "allowCredentials": allow.into_iter().map(|id| serde_json::json!({
            "type": "public-key",
            "id": id
        })).collect::<Vec<_>>(),
    }))
    .into_response()
}

#[derive(Deserialize)]
struct LoginFinishReq {
    id: String,
    #[serde(rename = "clientDataJSON")]
    client_data_json: String,
    #[serde(rename = "authenticatorData")]
    authenticator_data: String,
    signature: String,
}

async fn login_finish(
    State(state): State<Arc<AppState>>,
    Json(req): Json<LoginFinishReq>,
) -> Response {
    match state
        .auth
        .finish_login(
            &req.id,
            &req.client_data_json,
            &req.authenticator_data,
            &req.signature,
        )
        .await
    {
        Ok((jwt, redirect)) => {
            let redirect_url = build_redirect_url(&redirect, &jwt, &state.config.gateway_wss_url);
            Json(serde_json::json!({
                "ok": true,
                "jwt": jwt,
                "gateway": state.config.gateway_wss_url,
                "redirectUrl": redirect_url,
            }))
            .into_response()
        }
        Err(msg) => (
            StatusCode::UNAUTHORIZED,
            Json(serde_json::json!({ "ok": false, "error": msg })),
        )
            .into_response(),
    }
}

#[derive(Deserialize)]
struct PinLoginReq {
    pin: String,
    redirect: Option<String>,
}

async fn pin_login(
    State(state): State<Arc<AppState>>,
    Json(req): Json<PinLoginReq>,
) -> Response {
    if !state.auth.verify_dev_pin(&req.pin) {
        return (
            StatusCode::UNAUTHORIZED,
            Json(serde_json::json!({ "ok": false, "error": "Invalid PIN" })),
        )
            .into_response();
    }
    let jwt = match state.auth.mint_jwt("dev-pin") {
        Ok(t) => t,
        Err(e) => {
            return (
                StatusCode::INTERNAL_SERVER_ERROR,
                Json(serde_json::json!({ "ok": false, "error": e })),
            )
                .into_response();
        }
    };
    let redirect = sanitize_redirect(req.redirect.as_deref());
    let redirect_url = build_redirect_url(&redirect, &jwt, &state.config.gateway_wss_url);
    Json(serde_json::json!({
        "ok": true,
        "jwt": jwt,
        "gateway": state.config.gateway_wss_url,
        "redirectUrl": redirect_url,
    }))
    .into_response()
}

#[derive(Deserialize)]
struct WsQuery {
    token: Option<String>,
}

fn extract_ws_token(headers: &HeaderMap, query: &WsQuery) -> Option<String> {
    if let Some(auth_val) = headers.get(header::AUTHORIZATION).and_then(|v| v.to_str().ok()) {
        if let Some(tok) = auth_val
            .strip_prefix("Bearer ")
            .or_else(|| auth_val.strip_prefix("bearer "))
        {
            let t = tok.trim();
            if !t.is_empty() {
                return Some(t.to_string());
            }
        }
    }
    query.token.as_deref().map(str::trim).filter(|s| !s.is_empty()).map(str::to_string)
}

async fn ws_bridge(
    State(state): State<Arc<AppState>>,
    headers: HeaderMap,
    Query(q): Query<WsQuery>,
    ws: WebSocketUpgrade,
) -> Response {
    let Some(token) = extract_ws_token(&headers, &q) else {
        state.record_auth_reject("missing bearer token").await;
        eprintln!("ws/bridge 401: missing bearer token");
        return (StatusCode::UNAUTHORIZED, "missing bearer token").into_response();
    };
    if let Err(err) = state.auth.verify_jwt(&token) {
        state.record_auth_reject(err).await;
        eprintln!("ws/bridge 401: {err}");
        return (StatusCode::UNAUTHORIZED, err).into_response();
    }
    ws.max_message_size(16 * 1024 * 1024)
        .on_upgrade(move |socket| handle_bridge_socket(state, socket))
}

async fn handle_bridge_socket(state: Arc<AppState>, socket: WebSocket) {
    let (mut ws_tx, mut ws_rx) = socket.split();
    let (out_tx, mut out_rx) = mpsc::channel::<SocketCommand>(128);
    let session_id = state.register_bridge(out_tx.clone()).await;

    let writer = tokio::spawn(async move {
        while let Some(cmd) = out_rx.recv().await {
            match cmd {
                SocketCommand::Send(msg) => {
                    let is_stop = matches!(msg, GatewayToPhone::Stop {});
                    let Ok(text) = serde_json::to_string(&msg) else {
                        continue;
                    };
                    if ws_tx.send(Message::Text(text.into())).await.is_err() {
                        break;
                    }
                    if is_stop {
                        let _ = ws_tx.send(Message::Close(None)).await;
                        break;
                    }
                }
                SocketCommand::ReplaceClose => {
                    let _ = ws_tx
                        .send(Message::Close(Some(CloseFrame {
                            code: 1000,
                            reason: "replaced".into(),
                        })))
                        .await;
                    break;
                }
            }
        }
    });

    let mut ping_tick = tokio::time::interval(WS_PING_INTERVAL);
    ping_tick.tick().await; // skip immediate initial tick
    let mut last_activity = Instant::now();
    let disconnect_reason: &str;

    loop {
        tokio::select! {
            _ = ping_tick.tick() => {
                if last_activity.elapsed() >= WS_DEAD_TIMEOUT {
                    disconnect_reason = "dead_timeout";
                    break;
                }
                match out_tx.try_send(SocketCommand::Send(GatewayToPhone::Ping { ts: unix_ms() })) {
                    Ok(()) | Err(mpsc::error::TrySendError::Full(_)) => {}
                    Err(mpsc::error::TrySendError::Closed(_)) => {
                        disconnect_reason = "writer_closed";
                        break;
                    }
                }
            }
            next_msg = ws_rx.next() => {
                let msg = match next_msg {
                    Some(Ok(m)) => m,
                    Some(Err(e)) => {
                        eprintln!("bridge session={session_id} read error: {e}");
                        disconnect_reason = "read_error";
                        break;
                    }
                    None => {
                        disconnect_reason = "read_eof";
                        break;
                    }
                };
                last_activity = Instant::now();
                match msg {
                    Message::Text(text) => {
                        let Ok(env) = serde_json::from_str::<PhoneToGateway>(&text) else {
                            continue;
                        };
                        match env {
                            PhoneToGateway::Hello {
                                device,
                                ios,
                                wda_ready,
                                wda_authorized,
                                transport,
                            } => {
                                state
                                    .set_hello(
                                        session_id,
                                        device,
                                        ios,
                                        wda_ready,
                                        wda_authorized.unwrap_or(wda_ready),
                                        transport,
                                    )
                                    .await;
                            }
                            PhoneToGateway::HttpResp {
                                id,
                                status,
                                headers,
                                body_b64,
                            } => {
                                let tx_opt = state.pending.lock().await.remove(&id);
                                if let Some(resp_tx) = tx_opt {
                                    let _ = resp_tx.send(HttpRespData {
                                        status,
                                        headers,
                                        body_b64,
                                    });
                                }
                            }
                            PhoneToGateway::Syslog { lines } => {
                                state.push_syslog(lines).await;
                            }
                            PhoneToGateway::Ping { ts } => {
                                let _ = out_tx.try_send(SocketCommand::Send(GatewayToPhone::Pong { ts }));
                            }
                            PhoneToGateway::Pong { ts } => {
                                if ts > 0 {
                                    let now = unix_ms();
                                    if now >= ts {
                                        state.set_rtt_ms(now - ts);
                                    }
                                }
                            }
                        }
                    }
                    Message::Binary(bin) => {
                        if let Ok((hdr, payload)) = BinaryFrameHeader::decode(&bin) {
                            if (hdr.kind == FRAME_KIND_JPEG || hdr.kind == FRAME_KIND_H264)
                                && !payload.is_empty()
                            {
                                state
                                    .push_frame(hdr.kind, hdr.width, hdr.height, payload.to_vec())
                                    .await;
                            }
                        }
                    }
                    Message::Pong(_) => {}
                    Message::Close(_) => {
                        disconnect_reason = "client_close";
                        break;
                    }
                    _ => {}
                }
            }
        }
    }

    state.unregister_bridge(session_id, disconnect_reason).await;
    writer.abort();
}

fn html_escape_js(s: &str) -> String {
    s.replace('\\', "\\\\")
        .replace('\'', "\\'")
        .replace('"', "\\\"")
        .replace('<', "\\u003c")
        .replace('>', "\\u003e")
}

const PASSKEY_HTML: &str = r##"<!doctype html>
<html lang="en">
<head>
<meta charset="utf-8">
<meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
<title>T3 Phone Bridge</title>
<style>
  :root { color-scheme: dark; }
  * { box-sizing: border-box; }
  body {
    margin: 0; min-height: 100svh; display: flex; align-items: center; justify-content: center;
    background: #0b0d10; color: #f2f5f7; font: 16px/1.4 -apple-system, BlinkMacSystemFont, system-ui, sans-serif;
    padding: 24px;
  }
  .card {
    width: 100%; max-width: 360px; background: #14181e; border: 1px solid #232a33;
    border-radius: 20px; padding: 28px 24px; text-align: center;
  }
  .icon {
    width: 56px; height: 56px; margin: 0 auto 16px; border-radius: 16px;
    background: #1b222c; display: grid; place-items: center;
  }
  h1 { margin: 0 0 6px; font-size: 20px; font-weight: 600; letter-spacing: -0.02em; }
  p { margin: 0 0 22px; color: #8c98a6; font-size: 14px; }
  button {
    width: 100%; padding: 14px 16px; border: 0; border-radius: 12px;
    background: #2f80ed; color: #fff; font: 600 16px/1 system-ui, sans-serif; cursor: pointer;
  }
  button.secondary { background: #202731; color: #d5dde5; margin-top: 10px; font-weight: 500; }
  button:disabled { opacity: 0.55; cursor: default; }
  input {
    width: 100%; padding: 12px 14px; margin-top: 10px; border-radius: 10px;
    border: 1px solid #2b3440; background: #0e1217; color: #f2f5f7; font-size: 15px;
  }
  .sep { height: 1px; background: #232a33; margin: 18px 0; }
  #err { margin-top: 14px; color: #ff6b6b; font-size: 13px; min-height: 18px; }
  .hidden { display: none; }
</style>
</head>
<body>
<div class="card">
  <div class="icon">
    <svg width="26" height="26" viewBox="0 0 24 24" fill="none" stroke="#60a5fa" stroke-width="1.8" stroke-linecap="round" stroke-linejoin="round">
      <path d="M12 22s8-4 8-10V5l-8-3-8 3v7c0 6 8 10 8 10z"/>
      <path d="m9 12 2 2 4-4"/>
    </svg>
  </div>
  <h1>T3 Phone Bridge</h1>
  <p id="sub">Approve remote session with Face ID</p>
  <button id="loginBtn">Approve</button>
  <button id="regBtn" class="secondary">Register Passkey</button>
  <div id="pinWrap" class="hidden">
    <div class="sep"></div>
    <input id="pinInput" type="password" inputmode="numeric" placeholder="PIN" autocomplete="one-time-code">
    <button id="pinBtn" class="secondary">Use PIN</button>
  </div>
  <div id="err"></div>
</div>
<script>
const REDIRECT = "__REDIRECT__";
const HAS_PASSKEY = __HAS_PASSKEY__;
const DEV_PIN = __DEV_PIN__;
const errEl = document.getElementById("err");
const loginBtn = document.getElementById("loginBtn");
const regBtn = document.getElementById("regBtn");
if (!HAS_PASSKEY) {
  loginBtn.classList.add("hidden");
  regBtn.classList.remove("secondary");
  document.getElementById("sub").textContent = "Create a Passkey for this device";
}
if (DEV_PIN) document.getElementById("pinWrap").classList.remove("hidden");

const b64uToBuf = (s) => {
  const pad = "=".repeat((4 - (s.length % 4)) % 4);
  const bin = atob(s.replace(/-/g, "+").replace(/_/g, "/") + pad);
  return Uint8Array.from(bin, (c) => c.charCodeAt(0)).buffer;
};
const bufToB64u = (b) =>
  btoa(String.fromCharCode(...new Uint8Array(b))).replace(/\+/g, "-").replace(/\//g, "_").replace(/=+$/g, "");

async function post(url, body) {
  const r = await fetch(url, { method: "POST", headers: { "Content-Type": "application/json" }, body: JSON.stringify(body) });
  const j = await r.json().catch(() => ({}));
  if (!r.ok) throw new Error(j.error || "Request failed");
  return j;
}

loginBtn.onclick = async () => {
  errEl.textContent = "";
  try {
    const opts = await post("/auth/login/start", { redirect: REDIRECT });
    opts.challenge = b64uToBuf(opts.challenge);
    opts.allowCredentials = (opts.allowCredentials || []).map((c) => ({ ...c, id: b64uToBuf(c.id) }));
    const cred = await navigator.credentials.get({ publicKey: opts });
    const res = await post("/auth/login/finish", {
      id: bufToB64u(cred.rawId),
      clientDataJSON: bufToB64u(cred.response.clientDataJSON),
      authenticatorData: bufToB64u(cred.response.authenticatorData),
      signature: bufToB64u(cred.response.signature),
    });
    location.href = res.redirectUrl;
  } catch (e) { errEl.textContent = e.message || String(e); }
};

regBtn.onclick = async () => {
  errEl.textContent = "";
  try {
    const opts = await post("/auth/register/start", { redirect: REDIRECT, label: "iPhone" });
    opts.challenge = b64uToBuf(opts.challenge);
    opts.user.id = b64uToBuf(opts.user.id);
    opts.excludeCredentials = (opts.excludeCredentials || []).map((c) => ({ ...c, id: b64uToBuf(c.id) }));
    const cred = await navigator.credentials.create({ publicKey: opts });
    const res = await post("/auth/register/finish", {
      id: bufToB64u(cred.rawId),
      clientDataJSON: bufToB64u(cred.response.clientDataJSON),
      attestationObject: bufToB64u(cred.response.attestationObject),
      label: "iPhone",
    });
    location.href = res.redirectUrl;
  } catch (e) { errEl.textContent = e.message || String(e); }
};

if (DEV_PIN) {
  document.getElementById("pinBtn").onclick = async () => {
    errEl.textContent = "";
    try {
      const pin = document.getElementById("pinInput").value;
      const res = await post("/auth/pin", { pin, redirect: REDIRECT });
      location.href = res.redirectUrl;
    } catch (e) { errEl.textContent = e.message || String(e); }
  };
}
</script>
</body>
</html>
"##;
