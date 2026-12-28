use std::sync::Arc;
use std::time::Duration;

use base64::engine::general_purpose::STANDARD as BASE64_STD;
use base64::Engine as _;
use futures_util::{SinkExt, StreamExt};
use tokio::net::TcpListener;
use tokio_tungstenite::tungstenite::Message;

use t3_bridge_gateway::auth::AuthState;
use t3_bridge_gateway::protocol::{
    encode_binary_frame, GatewayToPhone, PhoneToGateway, FRAME_KIND_JPEG,
};
use t3_bridge_gateway::state::{AppState, GatewayConfig};
use t3_bridge_gateway::{routes_ctl, routes_public, routes_wda};

async fn spawn_gateway(dev_pin: Option<&str>) -> (String, String, String, Arc<AppState>) {
    let pub_l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let wda_l = TcpListener::bind("127.0.0.1:0").await.unwrap();
    let ctl_l = TcpListener::bind("127.0.0.1:0").await.unwrap();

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

    let frame_res = client
        .get(format!("http://{ctl_addr}/frame.jpg"))
        .send()
        .await
        .unwrap();
    assert_eq!(frame_res.status(), 200);
    assert_eq!(frame_res.headers().get("X-Frame-Width").unwrap(), "603");
    assert_eq!(frame_res.headers().get("X-Frame-Height").unwrap(), "1311");
    assert_eq!(frame_res.bytes().await.unwrap().as_ref(), fake_jpeg.as_slice());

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
                    GatewayToPhone::Pong { .. } => {}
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
