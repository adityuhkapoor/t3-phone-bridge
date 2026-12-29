use std::sync::Arc;
use std::time::Duration;

use axum::serve::{Listener, ListenerExt};
use base64::engine::general_purpose::STANDARD as BASE64_STD;
use base64::Engine as _;
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

use t3_bridge_gateway::auth::AuthState;
use t3_bridge_gateway::protocol::{
    encode_binary_frame, GatewayToPhone, PhoneToGateway, FRAME_KIND_H264, FRAME_KIND_JPEG,
};
use t3_bridge_gateway::state::{AppState, GatewayConfig};
use t3_bridge_gateway::{routes_ctl, routes_public, routes_wda};

async fn spawn_gateway(dev_pin: Option<&str>) -> (String, String, String, Arc<AppState>) {
    let pub_l = TcpListener::bind("127.0.0.1:0")
        .await
        .unwrap()
        .tap_io(|s| {
            let _ = s.set_nodelay(true);
        });
    let wda_l = TcpListener::bind("127.0.0.1:0")
        .await
        .unwrap()
        .tap_io(|s| {
            let _ = s.set_nodelay(true);
        });
    let ctl_l = TcpListener::bind("127.0.0.1:0")
        .await
        .unwrap()
        .tap_io(|s| {
            let _ = s.set_nodelay(true);
        });

    let pub_addr = pub_l.local_addr().unwrap().to_string();
    let wda_addr = wda_l.local_addr().unwrap().to_string();
    let ctl_addr = ctl_l.local_addr().unwrap().to_string();

    let dir = std::env::temp_dir().join(format!("t3gw-e2e-{}", rand::random::<u64>()));
    let origin = format!("http://{pub_addr}");
    let wss_url = format!("ws://{pub_addr}/ws/bridge");
    let auth = Arc::new(
        AuthState::load(
            &dir,
            "127.0.0.1".into(),
            origin.clone(),
            1800,
            dev_pin.map(str::to_string),
            None,
        )
        .unwrap(),
    );
    let state = AppState::new(
        GatewayConfig {
            public_addr: pub_addr.clone(),
            wda_addr: wda_addr.clone(),
            ctl_addr: ctl_addr.clone(),
            public_url: origin.clone(),
            gateway_wss_url: wss_url,
            rp_id: "127.0.0.1".into(),
            origin,
            wda_timeout: Duration::from_secs(5),
            wda_hold: Duration::from_millis(800),
            jwt_ttl_sec: 1800,
            dev_pin_enabled: dev_pin.is_some(),
        },
        auth,
    );

    let s1 = state.clone();
    tokio::spawn(async move {
        let _ = axum::serve(pub_l, routes_public::router(s1)).await;
    });
    let s2 = state.clone();
    tokio::spawn(async move {
        let _ = axum::serve(wda_l, routes_wda::router(s2)).await;
    });
    let s3 = state.clone();
    tokio::spawn(async move {
        let _ = axum::serve(ctl_l, routes_ctl::router(s3)).await;
    });

    (pub_addr, wda_addr, ctl_addr, state)
}

#[tokio::test]
async fn e2e_auth_ws_proxy_frame_syslog_and_stop() {
    let (pub_addr, wda_addr, ctl_addr, state) = spawn_gateway(Some("4242")).await;
    let client = reqwest::Client::new();

    // 1. Unauthorized WS upgrade must return 401.
    let bad_ws = tokio_tungstenite::connect_async(format!("ws://{pub_addr}/ws/bridge")).await;
    assert!(bad_ws.is_err());

    let bad_tok =
        tokio_tungstenite::connect_async(format!("ws://{pub_addr}/ws/bridge?token=bad.jwt.sig"))
            .await;
    assert!(bad_tok.is_err());

    // 2. Wrong PIN rejected, right PIN issues JWT + t3bridge:// redirect.
    let bad_pin = client
        .post(format!("http://{pub_addr}/auth/pin"))
        .json(&serde_json::json!({ "pin": "0000" }))
        .send()
        .await
        .unwrap();
    assert_eq!(bad_pin.status(), 401);

    let pin_resp: serde_json::Value = client
        .post(format!("http://{pub_addr}/auth/pin"))
        .json(&serde_json::json!({ "pin": "4242", "redirect": "t3bridge://auth" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(pin_resp["ok"], true);
    let jwt = pin_resp["jwt"].as_str().unwrap().to_string();
    assert!(pin_resp["redirectUrl"]
        .as_str()
        .unwrap()
        .starts_with("t3bridge://auth?jwt="));

    // 3. Before phone connects, WDA proxy returns 503.
    let pre_wda = client
        .get(format!("http://{wda_addr}/status"))
        .send()
        .await
        .unwrap();
    assert_eq!(pre_wda.status(), 503);

    // 4. Mock iPhone connects via authenticated WSS (?token=<jwt>).
    let ws_url = format!("ws://{pub_addr}/ws/bridge?token={jwt}");
    let (ws_stream, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();
    let (mut ws_tx, mut ws_rx) = ws_stream.split();

    // Send hello
    let hello = serde_json::to_string(&PhoneToGateway::Hello {
        device: "TestPhone".into(),
        ios: "18.7.8".into(),
        wda_ready: true,
        wda_authorized: Some(true),
        transport: "loopback".into(),
    })
    .unwrap();
    ws_tx.send(Message::Text(hello.into())).await.unwrap();

    // Send binary JPEG frame
    let fake_jpeg = vec![0xff, 0xd8, 0xff, 0xe0, 0xaa, 0xbb, 0xcc, 0xff, 0xd9];
    let frame_msg = encode_binary_frame(FRAME_KIND_JPEG, 603, 1311, &fake_jpeg);
    ws_tx.send(Message::Binary(frame_msg.into())).await.unwrap();

    // Send syslog batch
    let log_msg = serde_json::to_string(&PhoneToGateway::Syslog {
        lines: vec!["line one".into(), "line two".into()],
    })
    .unwrap();
    ws_tx.send(Message::Text(log_msg.into())).await.unwrap();

    // Wait briefly for frames/syslog to land.
    tokio::time::sleep(Duration::from_millis(80)).await;

    // 5. Verify /status, /frame.jpg, and /syslog on localhost control listener.
    let st: serde_json::Value = client
        .get(format!("http://{ctl_addr}/status"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(st["bridgeConnected"], true);
    assert_eq!(st["device"], "TestPhone");
    assert_eq!(st["wdaReady"], true);
    assert_eq!(st["wdaAuthorized"], true);
    assert_eq!(st["framesReceived"], 1);
    assert_eq!(st["syslogLines"], 2);
    assert_eq!(st["wsConnects"], 1);
    assert_eq!(st["authRejects"], 2);
    assert_eq!(st["lastAuthError"], "invalid jwt signature");

    let frame_res = client
        .get(format!("http://{ctl_addr}/frame.jpg"))
        .send()
        .await
        .unwrap();
    assert_eq!(frame_res.status(), 200);
    assert_eq!(frame_res.headers().get("X-Frame-Width").unwrap(), "603");
    assert_eq!(frame_res.headers().get("X-Frame-Height").unwrap(), "1311");
    assert_eq!(frame_res.bytes().await.unwrap().as_ref(), fake_jpeg.as_slice());

    let frame_alias_res = client
        .get(format!("http://{ctl_addr}/frame"))
        .send()
        .await
        .unwrap();
    assert_eq!(frame_alias_res.status(), 200);
    assert_eq!(
        frame_alias_res.bytes().await.unwrap().as_ref(),
        fake_jpeg.as_slice()
    );

    let log_res: serde_json::Value = client
        .get(format!("http://{ctl_addr}/syslog?tail=10"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(log_res["count"], 2);
    assert_eq!(log_res["lines"][0], "line one");

    // 6. Verify transparent WDA HTTP reverse proxy (POST JSON echo + GET status).
    let (stop_tx, stop_rx) = tokio::sync::oneshot::channel::<()>();
    let phone_task = tokio::spawn(async move {
        while let Some(Ok(msg)) = ws_rx.next().await {
            if let Message::Text(t) = msg {
                match serde_json::from_str::<GatewayToPhone>(&t).unwrap() {
                    GatewayToPhone::HttpReq {
                        id,
                        method,
                        path,
                        body_b64,
                        ..
                    } => {
                        let body = serde_json::json!({
                            "value": { "ready": true, "method": method, "path": path, "gotBody": !body_b64.is_empty() }
                        });
                        let resp = PhoneToGateway::HttpResp {
                            id,
                            status: 200,
                            headers: vec![("Content-Type".into(), "application/json".into())],
                            body_b64: BASE64_STD.encode(serde_json::to_vec(&body).unwrap()),
                        };
                        ws_tx
                            .send(Message::Text(serde_json::to_string(&resp).unwrap().into()))
                            .await
                            .unwrap();
                    }
                    GatewayToPhone::Stop {} => {
                        let _ = stop_tx.send(());
                        break;
                    }
                    GatewayToPhone::Ping { ts } => {
                        let pong = serde_json::to_string(&PhoneToGateway::Pong { ts }).unwrap();
                        ws_tx.send(Message::Text(pong.into())).await.unwrap();
                    }
                    GatewayToPhone::Pong { .. } | GatewayToPhone::AgentState { .. } => {}
                }
            }
        }
    });

    let wda_get: serde_json::Value = client
        .get(format!("http://{wda_addr}/status"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(wda_get["value"]["ready"], true);
    assert_eq!(wda_get["value"]["method"], "GET");
    assert_eq!(wda_get["value"]["path"], "/status");

    let wda_post: serde_json::Value = client
        .post(format!("http://{wda_addr}/session?foo=1"))
        .json(&serde_json::json!({ "capabilities": {} }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(wda_post["value"]["method"], "POST");
    assert_eq!(wda_post["value"]["path"], "/session?foo=1");
    assert_eq!(wda_post["value"]["gotBody"], true);

    // 7. POST /stop sends {"type":"stop"} to the phone and tears down session.
    let stop_res: serde_json::Value = client
        .post(format!("http://{ctl_addr}/stop"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(stop_res["stopSent"], true);

    tokio::time::timeout(Duration::from_secs(2), stop_rx)
        .await
        .expect("phone should receive stop")
        .unwrap();
    let _ = phone_task.await;
    drop(state);
}

#[tokio::test]
async fn reconnect_replaces_without_stop_wda_hold_refresh_and_setup() {
    let (pub_addr, wda_addr, ctl_addr, state) = spawn_gateway(Some("9999")).await;
    let client = reqwest::Client::new();

    // GET /auth/setup returns generic t3bridge://config deep link.
    let setup: serde_json::Value = client
        .get(format!("http://{pub_addr}/auth/setup"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert!(setup["setupUrl"]
        .as_str()
        .unwrap()
        .starts_with("t3bridge://config?url="));

    // Mint JWT and verify POST /auth/refresh rejects unauth and rotates valid token.
    let bad_refresh = client
        .post(format!("http://{pub_addr}/auth/refresh"))
        .send()
        .await
        .unwrap();
    assert_eq!(bad_refresh.status(), 401);

    let pin_resp: serde_json::Value = client
        .post(format!("http://{pub_addr}/auth/pin"))
        .json(&serde_json::json!({ "pin": "9999" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let jwt = pin_resp["jwt"].as_str().unwrap().to_string();

    let refresh_resp: serde_json::Value = client
        .post(format!("http://{pub_addr}/auth/refresh"))
        .bearer_auth(&jwt)
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(refresh_resp["ok"], true);
    let jwt2 = refresh_resp["jwt"].as_str().unwrap().to_string();
    assert!(state.auth.verify_jwt(&jwt2).is_ok());

    // First phone socket connects.
    let ws_url = format!("ws://{pub_addr}/ws/bridge?token={jwt2}");
    let (ws1, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();
    let (mut ws1_tx, mut ws1_rx) = ws1.split();
    let pong = serde_json::to_string(&PhoneToGateway::Pong {
        ts: t3_bridge_gateway::state::unix_ms().saturating_sub(42),
    })
    .unwrap();
    ws1_tx.send(Message::Text(pong.into())).await.unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;

    let st_res = client
        .get(format!("http://{ctl_addr}/status"))
        .send()
        .await
        .unwrap();
    assert!(st_res.headers().get("X-Bridge-RTT-Ms").is_some());
    let st: serde_json::Value = st_res.json().await.unwrap();
    assert!(st["rttMs"].as_u64().unwrap() >= 40);

    // Second socket replaces first: first must get Close(1000, "replaced"), NEVER {"type":"stop"}!
    let (ws2, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();
    let (ws2_tx, ws2_rx) = ws2.split();

    let old_ev = tokio::time::timeout(Duration::from_secs(2), async {
        while let Some(Ok(msg)) = ws1_rx.next().await {
            match msg {
                Message::Text(t) => {
                    assert!(!t.contains("\"stop\""), "reconnect MUST NOT send stop to old socket");
                }
                Message::Close(cf) => return cf,
                _ => {}
            }
        }
        None
    })
    .await
    .unwrap();
    assert_eq!(old_ev.unwrap().reason.as_str(), "replaced");

    // Disconnect ws2 and test 800ms WDA reconnect hold: request arrives while disconnected,
    // new socket connects 150ms later, request succeeds without 503!
    drop(ws2_tx);
    drop(ws2_rx);
    tokio::time::sleep(Duration::from_millis(60)).await;

    let wda_addr_c = wda_addr.clone();
    let client_c = client.clone();
    let req_task = tokio::spawn(async move {
        client_c
            .get(format!("http://{wda_addr_c}/status"))
            .send()
            .await
            .unwrap()
            .json::<serde_json::Value>()
            .await
            .unwrap()
    });

    tokio::time::sleep(Duration::from_millis(150)).await;
    let (ws3, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();
    let (mut ws3_tx, mut ws3_rx) = ws3.split();
    if let Some(Ok(Message::Text(t))) = ws3_rx.next().await {
        if let GatewayToPhone::HttpReq { id, .. } = serde_json::from_str(&t).unwrap() {
            let body = serde_json::json!({ "value": { "held": true } });
            let resp = PhoneToGateway::HttpResp {
                id,
                status: 200,
                headers: vec![("Content-Type".into(), "application/json".into())],
                body_b64: BASE64_STD.encode(serde_json::to_vec(&body).unwrap()),
            };
            ws3_tx
                .send(Message::Text(serde_json::to_string(&resp).unwrap().into()))
                .await
                .unwrap();
        }
    }

    let held_resp = tokio::time::timeout(Duration::from_secs(2), req_task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(held_resp["value"]["held"], true);
}

#[tokio::test]
async fn e2e_wda_survives_wifi_5g_handoff_and_mjpg_skips_non_jpeg() {
    let (pub_addr, wda_addr, ctl_addr, _state) = spawn_gateway(Some("7777")).await;
    let client = reqwest::Client::new();

    let pin_resp: serde_json::Value = client
        .post(format!("http://{pub_addr}/auth/pin"))
        .json(&serde_json::json!({ "pin": "7777" }))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let jwt = pin_resp["jwt"].as_str().unwrap().to_string();
    let ws_url = format!("ws://{pub_addr}/ws/bridge?token={jwt}");

    // 1. Connect ws1 (simulating Wi-Fi socket that stalls during handoff).
    let (ws1, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();
    let (mut ws1_tx, mut ws1_rx) = ws1.split();

    // Verify stream_mjpg skips non-JPEG (H.264) frame and emits only the next JPEG frame (no empty chunks).
    let h264_frame = encode_binary_frame(FRAME_KIND_H264, 603, 1311, &[0x00, 0x00, 0x00, 0x01]);
    ws1_tx
        .send(Message::Binary(h264_frame.into()))
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(40)).await;

    let mut mjpg_resp = client
        .get(format!("http://{ctl_addr}/stream.mjpg"))
        .send()
        .await
        .unwrap();
    let jpeg_payload = vec![0xff, 0xd8, 0xff, 0xe0, 0x11, 0x22, 0xff, 0xd9];
    let jpeg_frame = encode_binary_frame(FRAME_KIND_JPEG, 603, 1311, &jpeg_payload);
    ws1_tx
        .send(Message::Binary(jpeg_frame.into()))
        .await
        .unwrap();
    let chunk = tokio::time::timeout(Duration::from_secs(2), mjpg_resp.chunk())
        .await
        .unwrap()
        .unwrap()
        .expect("expected non-empty mjpg chunk");
    assert!(!chunk.is_empty(), "stream_mjpg must not yield empty chunk for non-JPEG frame");
    let chunk_s = String::from_utf8_lossy(&chunk);
    assert!(chunk_s.contains("Content-Type: image/jpeg"));
    assert!(chunk
        .windows(jpeg_payload.len())
        .any(|w| w == jpeg_payload.as_slice()));
    drop(mjpg_resp);

    // 2. In-flight POST /session/s1/wda/tap/0 survives ReplaceClose when ws2 replaces ws1 (Wi-Fi -> 5G).
    let client_c = client.clone();
    let wda_addr_c = wda_addr.clone();
    let tap_replace_task = tokio::spawn(async move {
        client_c
            .post(format!("http://{wda_addr_c}/session/s1/wda/tap/0"))
            .json(&serde_json::json!({ "x": 120, "y": 240 }))
            .send()
            .await
            .unwrap()
    });

    // ws1 receives the request but stalls (does not reply) as phone switches to 5G.
    expect_activity(&mut ws1_rx, "acting", "tap").await;
    let _req_on_ws1 = tokio::time::timeout(Duration::from_secs(2), ws1_rx.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();

    // ws2 connects on 5G, replacing ws1; gateway must transparently retry the in-flight tap on ws2!
    let (ws2, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();
    let (mut ws2_tx, mut ws2_rx) = ws2.split();

    expect_activity(&mut ws2_rx, "acting", "tap").await;
    let req_on_ws2 = tokio::time::timeout(Duration::from_secs(2), ws2_rx.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    if let Message::Text(t) = req_on_ws2 {
        match serde_json::from_str::<GatewayToPhone>(&t).unwrap() {
            GatewayToPhone::HttpReq {
                id, method, path, ..
            } => {
                assert_eq!(method, "POST");
                assert_eq!(path, "/session/s1/wda/tap/0");
                let body = serde_json::json!({ "value": { "tapped": true, "via": "ws2" } });
                let resp = PhoneToGateway::HttpResp {
                    id,
                    status: 200,
                    headers: vec![("Content-Type".into(), "application/json".into())],
                    body_b64: BASE64_STD.encode(serde_json::to_vec(&body).unwrap()),
                };
                ws2_tx
                    .send(Message::Text(serde_json::to_string(&resp).unwrap().into()))
                    .await
                    .unwrap();
            }
            other => panic!("expected retried HttpReq on ws2, got {other:?}"),
        }
    } else {
        panic!("expected text HttpReq on ws2");
    }

    let tap_replace_resp = tokio::time::timeout(Duration::from_secs(2), tap_replace_task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(tap_replace_resp.status(), 200);
    let tap_replace_json: serde_json::Value = tap_replace_resp.json().await.unwrap();
    assert_eq!(tap_replace_json["value"]["tapped"], true);
    assert_eq!(tap_replace_json["value"]["via"], "ws2");

    // 3. In-flight POST /session/s2/wda/tap/0 survives clean ws2 drop + ws3 reconnect 150ms later.
    let client_c2 = client.clone();
    let wda_addr_c2 = wda_addr.clone();
    let tap_drop_task = tokio::spawn(async move {
        client_c2
            .post(format!("http://{wda_addr_c2}/session/s2/wda/tap/0"))
            .json(&serde_json::json!({ "x": 50, "y": 90 }))
            .send()
            .await
            .unwrap()
    });

    expect_activity(&mut ws2_rx, "cooking", "").await;
    expect_activity(&mut ws2_rx, "acting", "tap").await;
    let _req_on_ws2_drop = tokio::time::timeout(Duration::from_secs(2), ws2_rx.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    drop(ws2_tx);
    drop(ws2_rx);
    tokio::time::sleep(Duration::from_millis(150)).await;

    let (ws3, _) = tokio_tungstenite::connect_async(&ws_url).await.unwrap();
    let (mut ws3_tx, mut ws3_rx) = ws3.split();
    expect_activity(&mut ws3_rx, "acting", "tap").await;
    let req_on_ws3 = tokio::time::timeout(Duration::from_secs(2), ws3_rx.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    if let Message::Text(t) = req_on_ws3 {
        match serde_json::from_str::<GatewayToPhone>(&t).unwrap() {
            GatewayToPhone::HttpReq { id, path, .. } => {
                assert_eq!(path, "/session/s2/wda/tap/0");
                let body = serde_json::json!({ "value": { "tapped": true, "via": "ws3" } });
                let resp = PhoneToGateway::HttpResp {
                    id,
                    status: 200,
                    headers: vec![("Content-Type".into(), "application/json".into())],
                    body_b64: BASE64_STD.encode(serde_json::to_vec(&body).unwrap()),
                };
                ws3_tx
                    .send(Message::Text(serde_json::to_string(&resp).unwrap().into()))
                    .await
                    .unwrap();
            }
            other => panic!("expected retried HttpReq on ws3, got {other:?}"),
        }
    } else {
        panic!("expected text HttpReq on ws3");
    }

    let tap_drop_resp = tokio::time::timeout(Duration::from_secs(2), tap_drop_task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(tap_drop_resp.status(), 200);
    let tap_drop_json: serde_json::Value = tap_drop_resp.json().await.unwrap();
    assert_eq!(tap_drop_json["value"]["via"], "ws3");

    // 4. If ws3 drops and never reconnects within wda_hold (800ms), returns 502 cleanly.
    let client_c3 = client.clone();
    let tap_fail_task = tokio::spawn(async move {
        client_c3
            .post(format!("http://{wda_addr}/session/s3/wda/tap/0"))
            .json(&serde_json::json!({ "x": 1, "y": 2 }))
            .send()
            .await
            .unwrap()
    });
    expect_activity(&mut ws3_rx, "cooking", "").await;
    expect_activity(&mut ws3_rx, "acting", "tap").await;
    let _req_on_ws3_fail = tokio::time::timeout(Duration::from_secs(2), ws3_rx.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    drop(ws3_tx);
    drop(ws3_rx);

    let fail_resp = tokio::time::timeout(Duration::from_secs(3), tap_fail_task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(fail_resp.status(), 502);
    let fail_json: serde_json::Value = fail_resp.json().await.unwrap();
    assert_eq!(fail_json["error"], "Phone bridge closed before responding");

    let final_st: serde_json::Value = client
        .get(format!("http://{ctl_addr}/status"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(final_st["bridgeConnected"], false);
    assert_eq!(final_st["wsConnects"], 3);
    assert_eq!(final_st["wsReplacements"], 1);
    assert_eq!(final_st["wsDisconnects"], 2);
    assert!(final_st["lastDisconnectReason"].is_string());
    assert!(final_st["lastDisconnectAgeMs"].is_u64());

    drop(ws1_tx);
    drop(ws1_rx);
}

type PhoneSocket =
    tokio_tungstenite::WebSocketStream<tokio_tungstenite::MaybeTlsStream<tokio::net::TcpStream>>;

async fn next_json(rx: &mut futures_util::stream::SplitStream<PhoneSocket>) -> Value {
    let msg = tokio::time::timeout(Duration::from_secs(2), rx.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    serde_json::from_str(msg.to_text().unwrap()).unwrap()
}

async fn expect_activity(
    rx: &mut futures_util::stream::SplitStream<PhoneSocket>,
    state: &str,
    verb: &str,
) -> Value {
    let msg = next_json(rx).await;
    assert_eq!(msg["type"], "agent_state");
    assert_eq!(msg["state"], state);
    assert_eq!(msg["action"], verb);
    assert!(msg["ts"].as_u64().unwrap() > 0);
    msg
}

#[tokio::test]
async fn refresh_rotates_both_tokens_and_only_access_opens_bridge() {
    let (public, _, _, app) = spawn_gateway(Some("1234")).await;
    let client = reqwest::Client::new();
    let pin: Value = client
        .post(format!("http://{public}/auth/pin"))
        .json(&json!({"pin": "1234"}))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    let refresh = pin["refresh"].as_str().unwrap();
    assert!(pin["redirectUrl"]
        .as_str()
        .unwrap()
        .ends_with(&format!("&refresh={refresh}")));
    let claims = app.auth.verify_refresh_or_access(refresh).unwrap();
    assert_eq!(claims.exp - claims.iat, 604_800);
    assert_eq!(claims.typ.as_deref(), Some("refresh"));
    let ws = &app.config.gateway_wss_url;
    let rejected = tokio_tungstenite::connect_async(format!("{ws}?token={refresh}")).await;
    assert!(
        matches!(rejected, Err(tokio_tungstenite::tungstenite::Error::Http(r)) if r.status() == 401)
    );

    let url = format!("http://{public}/auth/refresh");
    let mut pair = pin;
    for bearer in [false, true] {
        let request = client.post(&url);
        let request = if bearer {
            request.bearer_auth(pair["refresh"].as_str().unwrap())
        } else {
            request.json(&json!({"refresh": pair["refresh"]}))
        };
        let response = request.send().await.unwrap();
        assert_eq!(response.status(), 200);
        let next: Value = response.json().await.unwrap();
        assert_ne!(next["jwt"], pair["jwt"]);
        assert_ne!(next["refresh"], pair["refresh"]);
        assert_eq!(next["gateway"], *ws);
        assert_eq!(next["expiresInSec"], 1800);
        assert_eq!(next["refreshExpiresInSec"], 604_800);
        let rotated = app
            .auth
            .verify_refresh_or_access(next["refresh"].as_str().unwrap())
            .unwrap();
        assert_eq!(rotated.sub, claims.sub);
        assert_eq!(rotated.exp - rotated.iat, 604_800);
        assert_eq!(rotated.typ.as_deref(), Some("refresh"));
        pair = next;
    }
    let token = pair["jwt"].as_str().unwrap();
    assert_eq!(app.auth.verify_jwt(token).unwrap().sub, claims.sub);
    let _phone = tokio_tungstenite::connect_async(format!("{ws}?token={token}"))
        .await
        .unwrap();
    let bad = client
        .post(&url)
        .json(&json!({"refresh": "bad"}))
        .send()
        .await
        .unwrap();
    assert_eq!(bad.status(), 401);
}

#[tokio::test]
async fn agent_control_pushes_snapshot_and_replays_on_reconnect() {
    let (_, _, ctl, app) = spawn_gateway(None).await;
    let client = reqwest::Client::new();
    let url = format!("http://{ctl}/agent-state");
    let ws = format!(
        "{}?token={}",
        app.config.gateway_wss_url,
        app.auth.mint_jwt("test").unwrap()
    );
    let (phone, _) = tokio_tungstenite::connect_async(&ws).await.unwrap();
    let (_tx, mut rx) = phone.split();
    let bad = client
        .post(&url)
        .json(&json!({"state":"invalid"}))
        .send()
        .await
        .unwrap();
    assert_eq!(bad.status(), 400);
    let update = json!({"state":"needs_user","summary":"Choose a date","action":"tap","targetApp":"Calendar"});
    let response = client.post(&url).json(&update).send().await.unwrap();
    assert_eq!(response.status(), 200);
    let saved: Value = response.json().await.unwrap();
    let frame = expect_activity(&mut rx, "needs_user", "tap").await;
    let current: Value = client.get(&url).send().await.unwrap().json().await.unwrap();
    assert_eq!(saved, current);
    assert_eq!(saved["seq"], 1);
    assert_eq!(saved["updatedAtMs"], frame["ts"]);
    assert!(saved.get("decayGen").is_none());
    let status: Value = client
        .get(format!("http://{ctl}/status"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    for (field, key) in [
        ("state", "agentState"),
        ("summary", "agentSummary"),
        ("action", "agentAction"),
        ("targetApp", "agentTargetApp"),
    ] {
        assert_eq!(frame[field], update[field]);
        assert_eq!(saved[field], update[field]);
        assert_eq!(status[key], update[field]);
    }
    assert_eq!(status["agentUpdatedAtMs"], frame["ts"]);
    assert_eq!(status["agentSeq"], saved["seq"]);
    let (second, _) = tokio_tungstenite::connect_async(&ws).await.unwrap();
    let (_tx2, mut rx2) = second.split();
    assert_eq!(next_json(&mut rx2).await, frame);
}

#[tokio::test]
async fn wda_feedback_skips_health_checks_and_respects_explicit_overrides() {
    let (_, wda, ctl, app) = spawn_gateway(None).await;
    let ws = format!(
        "{}?token={}",
        app.config.gateway_wss_url,
        app.auth.mint_jwt("test").unwrap()
    );
    let (phone, _) = tokio_tungstenite::connect_async(ws).await.unwrap();
    let (mut tx, mut rx) = phone.split();
    let client = reqwest::Client::new();
    for (path, verb, explicit) in [
        ("/status", "", None),
        ("/session/1/window/size", "", None),
        ("/screenshot?format=png", "screenshot", None),
        ("/wda/tap/0", "tap", None),
        ("/source", "source", Some("needs_user")),
        ("/actions", "tap", Some("done")),
    ] {
        let url = format!("http://{wda}{path}");
        let request = if verb == "tap" {
            client.post(url)
        } else {
            client.get(url)
        };
        let call = tokio::spawn(request.send());
        if !verb.is_empty() {
            expect_activity(&mut rx, "acting", verb).await;
        }
        let req = next_json(&mut rx).await;
        assert_eq!(req["type"], "http_req");
        assert_eq!(req["path"], path);
        if let Some(state) = explicit {
            client
                .post(format!("http://{ctl}/agent-state"))
                .json(&json!({"state":state}))
                .send()
                .await
                .unwrap()
                .error_for_status()
                .unwrap();
            expect_activity(&mut rx, state, "").await;
        }
        let resp = json!({"type":"http_resp", "id":req["id"], "status":200});
        tx.send(Message::Text(resp.to_string().into()))
            .await
            .unwrap();
        assert_eq!(call.await.unwrap().unwrap().status(), 200);
        let snapshot = app.agent_snapshot().await;
        if let Some(expected) = explicit {
            assert_eq!(snapshot.state, expected);
        } else if verb.is_empty() {
            assert_eq!(snapshot.seq, 0);
        } else {
            expect_activity(&mut rx, "cooking", "").await;
            assert_eq!(snapshot.state, "cooking");
        }
    }
}

#[tokio::test(start_paused = true)]
async fn agent_decay_is_debounced_and_old_actions_cannot_override_newer_updates() {
    let (_, _, _, app) = spawn_gateway(None).await;
    let advance = |secs| async move {
        tokio::time::advance(Duration::from_secs(secs)).await;
        tokio::task::yield_now().await;
    };
    let first = app.set_agent_state("acting", "", "tap", "", Some(20)).await;
    let second = app
        .set_agent_state("acting", "", "type", "", Some(20))
        .await;
    app.finish_agent_action(first.seq).await;
    assert_eq!(app.agent_snapshot().await.action, "type");
    app.finish_agent_action(second.seq).await;
    advance(14).await;
    assert_eq!(app.agent_snapshot().await.state, "cooking");
    advance(2).await;
    assert_eq!(app.agent_snapshot().await.state, "idle");
    app.set_agent_state("cooking", "", "", "", Some(45)).await;
    advance(30).await;
    app.set_agent_state("cooking", "", "", "", Some(45)).await;
    advance(30).await;
    assert_eq!(app.agent_snapshot().await.state, "cooking");
    advance(16).await;
    assert_eq!(app.agent_snapshot().await.state, "idle");
    for state in ["needs_user", "done", "idle"] {
        app.set_agent_state("cooking", "", "", "", Some(45)).await;
        let saved = app.set_agent_state(state, "", "", "", None).await;
        advance(46).await;
        assert_eq!(app.agent_snapshot().await.seq, saved.seq);
    }
}

#[tokio::test]
async fn congested_socket_eventually_receives_latest_activity() {
    use t3_bridge_gateway::state::SocketCommand;
    let (_, _, _, app) = spawn_gateway(None).await;
    let (tx, mut rx) = tokio::sync::mpsc::channel(1);
    app.register_bridge(tx).await;
    let first = app.set_agent_state("acting", "", "tap", "", None).await;
    app.set_agent_state("cooking", "", "", "", None).await;
    let last = app.set_agent_state("needs_user", "", "", "", None).await;
    assert!(last.updated_at_ms > first.updated_at_ms);
    assert!(
        matches!(rx.recv().await, Some(SocketCommand::Send(GatewayToPhone::AgentState { state, .. })) if state == "acting")
    );
    let latest = tokio::time::timeout(Duration::from_secs(1), rx.recv())
        .await
        .unwrap();
    assert!(
        matches!(latest, Some(SocketCommand::Send(GatewayToPhone::AgentState { state, .. })) if state == "needs_user")
    );
}

#[tokio::test]
async fn heal_endpoint_reports_truthful_authorization_and_supports_interactive_query() {
    let (_, _, ctl, app) = spawn_gateway(None).await;
    let client = reqwest::Client::new();
    let ws = format!(
        "{}?token={}",
        app.config.gateway_wss_url,
        app.auth.mint_jwt("test").unwrap()
    );
    let (phone, _) = tokio_tungstenite::connect_async(&ws).await.unwrap();
    let (mut ws_tx, mut ws_rx) = phone.split();

    let scenarios: Vec<(&str, &str, u16, Value, bool, bool)> = vec![
        (
            "/heal",
            "/wda/heal",
            200,
            json!({
                "healed": true,
                "authorized": true,
                "value": { "healed": true, "authorized": true, "automationModeEnabled": true }
            }),
            true,
            false,
        ),
        (
            "/heal",
            "/wda/heal",
            503,
            json!({
                "healed": false,
                "authorized": false,
                "error": "com.apple.LocalAuthentication(-1004): User interaction is required.",
                "value": {
                    "healed": false,
                    "authorized": false,
                    "error": "com.apple.LocalAuthentication(-1004): User interaction is required."
                }
            }),
            false,
            false,
        ),
        (
            "/heal",
            "/wda/heal",
            200,
            json!({
                "value": { "healed": true, "authorized": false, "authError": "XCTDaemonErrorDomain(41)" }
            }),
            false,
            false,
        ),
        (
            "/heal?interactive=1",
            "/wda/heal?interactive=1",
            200,
            json!({
                "healed": true,
                "authorized": true,
                "value": { "healed": true, "authorized": true, "interactive": true }
            }),
            true,
            true,
        ),
    ];

    for (ctl_path, expected_wda_path, status_code, body, expected_ok, expected_interactive) in
        scenarios
    {
        let client_c = client.clone();
        let url = format!("http://{ctl}{ctl_path}");
        let req_task = tokio::spawn(async move {
            client_c
                .post(&url)
                .send()
                .await
                .unwrap()
                .json::<Value>()
                .await
                .unwrap()
        });

        let phone_req = next_json(&mut ws_rx).await;
        assert_eq!(phone_req["type"], "http_req");
        assert_eq!(phone_req["method"], "POST");
        assert_eq!(phone_req["path"], expected_wda_path);

        let resp = PhoneToGateway::HttpResp {
            id: phone_req["id"].as_str().unwrap().to_string(),
            status: status_code,
            headers: vec![("Content-Type".into(), "application/json".into())],
            body_b64: BASE64_STD.encode(serde_json::to_vec(&body).unwrap()),
        };
        ws_tx
            .send(Message::Text(serde_json::to_string(&resp).unwrap().into()))
            .await
            .unwrap();

        let ctl_json = tokio::time::timeout(Duration::from_secs(2), req_task)
            .await
            .unwrap()
            .unwrap();
        assert_eq!(ctl_json["ok"], expected_ok);
        assert_eq!(ctl_json["httpStatus"], status_code);
        assert_eq!(ctl_json["interactive"], expected_interactive);
        assert_eq!(ctl_json["heal"], body);
    }
}

#[tokio::test]
async fn heal_success_immediately_updates_cached_status_snapshot() {
    let (_, _, ctl, app) = spawn_gateway(None).await;
    let client = reqwest::Client::new();
    let ws = format!(
        "{}?token={}",
        app.config.gateway_wss_url,
        app.auth.mint_jwt("test").unwrap()
    );
    let (phone, _) = tokio_tungstenite::connect_async(&ws).await.unwrap();
    let (mut ws_tx, mut ws_rx) = phone.split();

    // Phone connects initially in unauthorized state, and gateway has a stale auth error.
    let hello = serde_json::to_string(&PhoneToGateway::Hello {
        device: "TestPhone".into(),
        ios: "18.7.8".into(),
        wda_ready: false,
        wda_authorized: Some(false),
        transport: "inproc_unauth".into(),
    })
    .unwrap();
    ws_tx.send(Message::Text(hello.into())).await.unwrap();
    app.record_auth_reject("stale auth error").await;
    tokio::time::sleep(Duration::from_millis(50)).await;

    let pre: Value = client
        .get(format!("http://{ctl}/status"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(pre["wdaReady"], false);
    assert_eq!(pre["wdaAuthorized"], false);
    assert_eq!(pre["transport"], "inproc_unauth");
    assert_eq!(pre["lastAuthError"], "stale auth error");

    // Failed heal MUST NOT flip cached health to ready.
    let fail_url = format!("http://{ctl}/heal");
    let fail_client = client.clone();
    let fail_task = tokio::spawn(async move {
        fail_client
            .post(&fail_url)
            .send()
            .await
            .unwrap()
            .json::<Value>()
            .await
            .unwrap()
    });
    let fail_req = next_json(&mut ws_rx).await;
    let fail_body = json!({"healed": false, "authorized": false, "error": "LAErrorNotInteractive"});
    ws_tx
        .send(Message::Text(
            serde_json::to_string(&PhoneToGateway::HttpResp {
                id: fail_req["id"].as_str().unwrap().to_string(),
                status: 503,
                headers: vec![("Content-Type".into(), "application/json".into())],
                body_b64: BASE64_STD.encode(serde_json::to_vec(&fail_body).unwrap()),
            })
            .unwrap()
            .into(),
        ))
        .await
        .unwrap();
    let fail_json = tokio::time::timeout(Duration::from_secs(2), fail_task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(fail_json["ok"], false);
    assert_eq!(fail_json["status"]["wdaReady"], false);
    assert_eq!(fail_json["status"]["wdaAuthorized"], false);
    assert_eq!(fail_json["status"]["transport"], "inproc_unauth");
    assert_eq!(fail_json["status"]["lastAuthError"], "stale auth error");

    // Successful heal MUST immediately refresh the returned status snapshot and subsequent /status.
    let ok_url = format!("http://{ctl}/heal");
    let ok_client = client.clone();
    let ok_task = tokio::spawn(async move {
        ok_client
            .post(&ok_url)
            .send()
            .await
            .unwrap()
            .json::<Value>()
            .await
            .unwrap()
    });
    let ok_req = next_json(&mut ws_rx).await;
    let ok_body = json!({"healed": true, "authorized": true, "value": {"healed": true, "authorized": true}});
    ws_tx
        .send(Message::Text(
            serde_json::to_string(&PhoneToGateway::HttpResp {
                id: ok_req["id"].as_str().unwrap().to_string(),
                status: 200,
                headers: vec![("Content-Type".into(), "application/json".into())],
                body_b64: BASE64_STD.encode(serde_json::to_vec(&ok_body).unwrap()),
            })
            .unwrap()
            .into(),
        ))
        .await
        .unwrap();
    let ok_json = tokio::time::timeout(Duration::from_secs(2), ok_task)
        .await
        .unwrap()
        .unwrap();
    assert_eq!(ok_json["ok"], true);
    assert_eq!(ok_json["status"]["wdaReady"], true);
    assert_eq!(ok_json["status"]["wdaAuthorized"], true);
    assert_eq!(ok_json["status"]["transport"], "inproc_wda");
    assert!(ok_json["status"]["lastAuthError"].is_null());

    let post: Value = client
        .get(format!("http://{ctl}/status"))
        .send()
        .await
        .unwrap()
        .json()
        .await
        .unwrap();
    assert_eq!(post["wdaReady"], true);
    assert_eq!(post["wdaAuthorized"], true);
    assert_eq!(post["transport"], "inproc_wda");
    assert!(post["lastAuthError"].is_null());
}
