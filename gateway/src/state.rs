use std::collections::{HashMap, VecDeque};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::Arc;
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use tokio::sync::{broadcast, mpsc, oneshot, Mutex, Notify, RwLock};

use crate::auth::AuthState;
use crate::protocol::{GatewayToPhone, HttpRespData};

pub const SYSLOG_RING_CAP: usize = 2000;

#[derive(Clone)]
pub struct FrameSnapshot {
    pub seq: u64,
    pub kind: u8,
    pub width: u32,
    pub height: u32,
    pub ts_ms: u64,
    pub received_at: Instant,
    pub bytes: Arc<Vec<u8>>,
}

#[derive(Clone, Default)]
pub struct BridgeMeta {
    pub session_id: u64,
    pub device: String,
    pub ios: String,
    pub transport: String,
    pub wda_ready: bool,
    pub wda_authorized: bool,
    pub connected_at: Option<Instant>,
}

#[derive(Clone, Default)]
pub struct BridgeDiagnostics {
    pub last_auth_error: Option<String>,
    pub last_disconnect_reason: Option<String>,
    pub last_disconnect_at: Option<Instant>,
}

#[derive(Debug, Clone)]
pub enum SocketCommand {
    Send(GatewayToPhone),
    ReplaceClose,
}

pub struct ActiveBridge {
    pub session_id: u64,
    pub tx: mpsc::Sender<SocketCommand>,
    agent_pending: AtomicBool,
}

#[derive(Clone)]
pub struct GatewayConfig {
    pub public_addr: String,
    pub wda_addr: String,
    pub ctl_addr: String,
    pub public_url: String,
    pub gateway_wss_url: String,
    pub rp_id: String,
    pub origin: String,
    pub wda_timeout: Duration,
    pub wda_hold: Duration,
    pub jwt_ttl_sec: u64,
    pub dev_pin_enabled: bool,
}

pub const RTT_UNKNOWN: u64 = u64::MAX;

#[derive(Clone, serde::Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AgentActivityState {
    pub state: String,
    pub summary: String,
    pub action: String,
    pub target_app: String,
    pub updated_at_ms: u64,
    pub seq: u64,
    #[serde(skip)]
    decay_gen: u64,
}

impl AgentActivityState {
    fn idle() -> Self {
        Self {
            state: "idle".into(),
            summary: String::new(),
            action: String::new(),
            target_app: String::new(),
            updated_at_ms: 0,
            seq: 0,
            decay_gen: 0,
        }
    }

    fn command(&self) -> SocketCommand {
        SocketCommand::Send(GatewayToPhone::AgentState {
            state: self.state.clone(),
            summary: self.summary.clone(),
            action: self.action.clone(),
            target_app: self.target_app.clone(),
            ts: self.updated_at_ms,
        })
    }
}

pub struct AppState {
    agent: Mutex<AgentActivityState>,
    pub config: GatewayConfig,
    pub auth: Arc<AuthState>,
    pub started_at: Instant,
    next_session_id: AtomicU64,
    next_req_id: AtomicU64,
    next_frame_seq: AtomicU64,
    pub frames_received: AtomicU64,
    pub bytes_received: AtomicU64,
    pub syslog_total: AtomicU64,
    pub http_proxied: AtomicU64,
    pub rtt_ms: AtomicU64,
    pub ws_connects: AtomicU64,
    pub ws_disconnects: AtomicU64,
    pub ws_replacements: AtomicU64,
    pub auth_rejects: AtomicU64,
    pub auth_expired_rejects: AtomicU64,

    pub bridge: RwLock<Option<ActiveBridge>>,
    pub bridge_notify: Arc<Notify>,
    pub meta: RwLock<BridgeMeta>,
    pub diagnostics: RwLock<BridgeDiagnostics>,
    pub pending: Mutex<HashMap<String, oneshot::Sender<HttpRespData>>>,

    pub latest_frame: RwLock<Option<FrameSnapshot>>,
    pub frame_tx: broadcast::Sender<FrameSnapshot>,

    pub syslog: RwLock<VecDeque<String>>,
    pub syslog_tx: broadcast::Sender<String>,
}

impl AppState {
    pub fn new(config: GatewayConfig, auth: Arc<AuthState>) -> Arc<Self> {
        let (frame_tx, _) = broadcast::channel(16);
        let (syslog_tx, _) = broadcast::channel(512);
        Arc::new(Self {
            agent: Mutex::new(AgentActivityState::idle()),
            config,
            auth,
            started_at: Instant::now(),
            next_session_id: AtomicU64::new(1),
            next_req_id: AtomicU64::new(1),
            next_frame_seq: AtomicU64::new(1),
            frames_received: AtomicU64::new(0),
            bytes_received: AtomicU64::new(0),
            syslog_total: AtomicU64::new(0),
            http_proxied: AtomicU64::new(0),
            rtt_ms: AtomicU64::new(RTT_UNKNOWN),
            ws_connects: AtomicU64::new(0),
            ws_disconnects: AtomicU64::new(0),
            ws_replacements: AtomicU64::new(0),
            auth_rejects: AtomicU64::new(0),
            auth_expired_rejects: AtomicU64::new(0),
            bridge: RwLock::new(None),
            bridge_notify: Arc::new(Notify::new()),
            meta: RwLock::new(BridgeMeta::default()),
            diagnostics: RwLock::new(BridgeDiagnostics::default()),
            pending: Mutex::new(HashMap::new()),
            latest_frame: RwLock::new(None),
            frame_tx,
            syslog: RwLock::new(VecDeque::with_capacity(SYSLOG_RING_CAP)),
            syslog_tx,
        })
    }

    pub async fn agent_snapshot(&self) -> AgentActivityState {
        self.agent.lock().await.clone()
    }

    pub async fn set_agent_state(
        self: &Arc<Self>,
        state: &str,
        summary: &str,
        action: &str,
        target_app: &str,
        auto_decay_secs: Option<u64>,
    ) -> AgentActivityState {
        let mut agent = self.agent.lock().await;
        let next = AgentActivityState {
            state: state.into(),
            summary: summary.into(),
            action: action.into(),
            target_app: target_app.into(),
            ..AgentActivityState::idle()
        };
        self.publish_agent(&mut agent, next).await;
        if let Some(secs) = auto_decay_secs {
            self.schedule_decay(agent.decay_gen, secs);
        }
        agent.clone()
    }

    pub async fn finish_agent_action(self: &Arc<Self>, seq: u64) {
        let mut agent = self.agent.lock().await;
        // Only the originating action may transition to cooking.
        if agent.seq == seq && agent.state == "acting" {
            let next = AgentActivityState {
                state: "cooking".into(),
                ..AgentActivityState::idle()
            };
            self.publish_agent(&mut agent, next).await;
            self.schedule_decay(agent.decay_gen, 15);
        }
    }

    async fn publish_agent(
        self: &Arc<Self>,
        current: &mut AgentActivityState,
        mut next: AgentActivityState,
    ) {
        next.seq = current.seq + 1;
        next.decay_gen = current.decay_gen + 1;
        // The phone uses this timestamp to deduplicate reconnect replays.
        next.updated_at_ms = unix_ms().max(current.updated_at_ms.saturating_add(1));
        *current = next;
        let slot = self.bridge.read().await;
        let Some(bridge) = slot.as_ref() else { return };
        if bridge.agent_pending.load(Ordering::Acquire) {
            return;
        }
        if let Err(mpsc::error::TrySendError::Full(_)) = bridge.tx.try_send(current.command()) {
            // Coalesce updates behind one waiter per congested socket without taking a write lock.
            if bridge
                .agent_pending
                .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                .is_err()
            {
                return;
            }
            let weak = Arc::downgrade(self);
            let session_id = bridge.session_id;
            let tx = bridge.tx.clone();
            tokio::spawn(async move {
                let Ok(permit) = tx.reserve().await else {
                    return;
                };
                let Some(app) = weak.upgrade() else { return };
                let agent = app.agent.lock().await;
                let slot = app.bridge.read().await;
                if let Some(active) = slot.as_ref().filter(|b| b.session_id == session_id) {
                    active.agent_pending.store(false, Ordering::Release);
                    permit.send(agent.command());
                }
            });
        }
    }

    fn schedule_decay(self: &Arc<Self>, generation: u64, secs: u64) {
        let weak = Arc::downgrade(self);
        let deadline = tokio::time::Instant::now() + Duration::from_secs(secs);
        tokio::spawn(async move {
            tokio::time::sleep_until(deadline).await;
            let Some(app) = weak.upgrade() else { return };
            let mut agent = app.agent.lock().await;
            if agent.decay_gen == generation {
                app.publish_agent(&mut agent, AgentActivityState::idle())
                    .await;
            }
        });
    }

    pub async fn register_bridge(&self, tx: mpsc::Sender<SocketCommand>) -> u64 {
        let session_id = self.next_session_id.fetch_add(1, Ordering::Relaxed);
        let old = {
            // Serialize replay with publication so a stale snapshot cannot arrive last.
            let agent = self.agent.lock().await;
            let mut slot = self.bridge.write().await;
            if agent.state != "idle" {
                let _ = tx.try_send(agent.command());
            }
            slot.replace(ActiveBridge {
                session_id,
                tx,
                agent_pending: AtomicBool::new(false),
            })
        };
        self.ws_connects.fetch_add(1, Ordering::Relaxed);
        self.rtt_ms.store(RTT_UNKNOWN, Ordering::Relaxed);
        {
            let mut meta = self.meta.write().await;
            *meta = BridgeMeta {
                session_id,
                connected_at: Some(Instant::now()),
                ..Default::default()
            };
        }
        if let Some(prev) = old {
            self.ws_replacements.fetch_add(1, Ordering::Relaxed);
            // Never send Stop on reconnect replacement; the old socket may simply be stale on LTE.
            let _ = prev.tx.try_send(SocketCommand::ReplaceClose);
            self.fail_all_pending().await;
            eprintln!(
                "bridge session={} replaced previous session={}",
                session_id, prev.session_id
            );
        } else {
            eprintln!("bridge session={} connected", session_id);
        }
        self.bridge_notify.notify_waiters();
        session_id
    }

    pub async fn unregister_bridge(&self, session_id: u64, reason: &str) {
        let removed = {
            let mut slot = self.bridge.write().await;
            if slot.as_ref().map(|b| b.session_id) == Some(session_id) {
                slot.take();
                true
            } else {
                false
            }
        };
        if removed {
            self.ws_disconnects.fetch_add(1, Ordering::Relaxed);
            self.rtt_ms.store(RTT_UNKNOWN, Ordering::Relaxed);
            let mut meta = self.meta.write().await;
            if meta.session_id == session_id {
                *meta = BridgeMeta::default();
            }
            drop(meta);
            {
                let mut diag = self.diagnostics.write().await;
                diag.last_disconnect_reason = Some(reason.to_string());
                diag.last_disconnect_at = Some(Instant::now());
            }
            self.fail_all_pending().await;
            eprintln!("bridge session={} disconnected reason={}", session_id, reason);
        }
    }

    pub async fn record_auth_reject(&self, reason: &str) {
        self.auth_rejects.fetch_add(1, Ordering::Relaxed);
        if reason == "jwt expired" {
            self.auth_expired_rejects.fetch_add(1, Ordering::Relaxed);
        }
        let mut diag = self.diagnostics.write().await;
        diag.last_auth_error = Some(reason.to_string());
    }

    pub fn set_rtt_ms(&self, rtt: u64) {
        self.rtt_ms.store(rtt, Ordering::Relaxed);
    }

    pub fn get_rtt_ms(&self) -> Option<u64> {
        let v = self.rtt_ms.load(Ordering::Relaxed);
        if v == RTT_UNKNOWN { None } else { Some(v) }
    }

    async fn fail_all_pending(&self) {
        let mut pending = self.pending.lock().await;
        pending.clear();
    }

    pub async fn set_hello(
        &self,
        session_id: u64,
        device: String,
        ios: String,
        wda_ready: bool,
        wda_authorized: bool,
        transport: String,
    ) {
        let mut meta = self.meta.write().await;
        if meta.session_id == session_id {
            meta.device = device;
            meta.ios = ios;
            meta.wda_ready = wda_ready;
            meta.wda_authorized = wda_authorized;
            meta.transport = transport;
        }
    }

    pub async fn mark_wda_healed(&self, session_id: u64) {
        {
            let mut meta = self.meta.write().await;
            if meta.session_id == session_id {
                meta.wda_ready = true;
                meta.wda_authorized = true;
                meta.transport = "inproc_wda".to_string();
            }
        }
        {
            let mut diag = self.diagnostics.write().await;
            diag.last_auth_error = None;
        }
    }

    pub fn alloc_req_id(&self) -> String {
        self.next_req_id.fetch_add(1, Ordering::Relaxed).to_string()
    }

    pub async fn push_frame(&self, kind: u8, width: u32, height: u32, payload: Vec<u8>) {
        let seq = self.next_frame_seq.fetch_add(1, Ordering::Relaxed);
        let len = payload.len() as u64;
        self.frames_received.fetch_add(1, Ordering::Relaxed);
        self.bytes_received.fetch_add(len, Ordering::Relaxed);
        let snap = FrameSnapshot {
            seq,
            kind,
            width,
            height,
            ts_ms: unix_ms(),
            received_at: Instant::now(),
            bytes: Arc::new(payload),
        };
        *self.latest_frame.write().await = Some(snap.clone());
        let _ = self.frame_tx.send(snap);
    }

    pub async fn push_syslog(&self, lines: Vec<String>) {
        if lines.is_empty() {
            return;
        }
        let mut ring = self.syslog.write().await;
        for line in lines {
            if ring.len() >= SYSLOG_RING_CAP {
                ring.pop_front();
            }
            let _ = self.syslog_tx.send(line.clone());
            ring.push_back(line);
            self.syslog_total.fetch_add(1, Ordering::Relaxed);
        }
    }

    pub async fn stop_active_bridge(&self) -> bool {
        let tx = {
            let slot = self.bridge.read().await;
            slot.as_ref().map(|b| b.tx.clone())
        };
        if let Some(tx) = tx {
            let _ = tx.send(SocketCommand::Send(GatewayToPhone::Stop {})).await;
            true
        } else {
            false
        }
    }

    pub async fn status_json(&self) -> serde_json::Value {
        let connected = self.bridge.read().await.is_some();
        let meta = self.meta.read().await.clone();
        let diag = self.diagnostics.read().await.clone();
        let frame = self.latest_frame.read().await.clone();
        let syslog_buf_len = self.syslog.read().await.len();
        let passkeys = self.auth.passkey_count().await;
        let agent = self.agent_snapshot().await;

        serde_json::json!({
            "agentState": agent.state,
            "agentSummary": agent.summary,
            "agentAction": agent.action,
            "agentTargetApp": agent.target_app,
            "agentUpdatedAtMs": agent.updated_at_ms,
            "agentSeq": agent.seq,
            "bridgeConnected": connected,
            "device": meta.device,
            "ios": meta.ios,
            "transport": meta.transport,
            "wdaReady": meta.wda_ready,
            "wdaAuthorized": meta.wda_authorized,
            "rttMs": self.get_rtt_ms(),
            "bridgeUptimeSec": meta.connected_at.map(|t| t.elapsed().as_secs()).unwrap_or(0),
            "framesReceived": self.frames_received.load(Ordering::Relaxed),
            "bytesReceived": self.bytes_received.load(Ordering::Relaxed),
            "frameWidth": frame.as_ref().map(|f| f.width).unwrap_or(0),
            "frameHeight": frame.as_ref().map(|f| f.height).unwrap_or(0),
            "frameSeq": frame.as_ref().map(|f| f.seq).unwrap_or(0),
            "lastFrameAgeMs": frame.as_ref().map(|f| f.received_at.elapsed().as_millis() as u64),
            "syslogLines": self.syslog_total.load(Ordering::Relaxed),
            "syslogBuffered": syslog_buf_len,
            "httpProxied": self.http_proxied.load(Ordering::Relaxed),
            "wsConnects": self.ws_connects.load(Ordering::Relaxed),
            "wsDisconnects": self.ws_disconnects.load(Ordering::Relaxed),
            "wsReplacements": self.ws_replacements.load(Ordering::Relaxed),
            "authRejects": self.auth_rejects.load(Ordering::Relaxed),
            "authExpiredRejects": self.auth_expired_rejects.load(Ordering::Relaxed),
            "lastAuthError": diag.last_auth_error,
            "lastDisconnectReason": diag.last_disconnect_reason,
            "lastDisconnectAgeMs": diag.last_disconnect_at.map(|t| t.elapsed().as_millis() as u64),
            "passkeysRegistered": passkeys,
            "devPinEnabled": self.config.dev_pin_enabled,
            "uptimeSec": self.started_at.elapsed().as_secs(),
        })
    }
}

pub fn unix_secs() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_secs()
}

pub fn unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .unwrap_or_default()
        .as_millis() as u64
}
