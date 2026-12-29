use base64::engine::general_purpose::STANDARD as B64;
use base64::Engine;
use futures_util::{SinkExt, StreamExt};
use idevice::provider::RsdProvider;
use idevice::remote_pairing::tunnel::connect_tls_psk_tunnel_native;
use idevice::remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket};
use idevice::services::dvt::xctest::listener::XCUITestListener;
use idevice::services::dvt::xctest::{AuthorizedPidGuard, TestConfig, XCUITestService};
use idevice::services::installation_proxy::InstallationProxyClient;
use idevice::services::mobile_image_mounter::ImageMounter;
use idevice::services::rsd::RsdHandshake;
use idevice::services::syslog_relay::SyslogRelayClient;
use idevice::tcp::adapter::Adapter;
use idevice::tcp::handle::AdapterHandle;
use idevice::RsdService;
use serde::{Deserialize, Serialize};
use serde_json::json;
use std::ffi::{CStr, CString};
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, SocketAddrV4, SocketAddrV6};
use std::os::raw::c_char;
use std::os::unix::io::FromRawFd;
use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, OnceLock};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};
use tokio::io::{AsyncBufReadExt, AsyncReadExt, AsyncWriteExt, BufReader};
use tokio::net::{TcpListener, TcpStream};
use tokio::sync::{mpsc, watch, Notify};
use tokio_tungstenite::tungstenite::client::IntoClientRequest;
use tokio_tungstenite::tungstenite::http::header::AUTHORIZATION;
use tokio_tungstenite::tungstenite::Message;

const DEFAULT_INGEST_PORT: u16 = 18101;
const DEFAULT_WDA_PORT: u16 = 8100;
const RP_PAIRING_PORT: u16 = 49152;
const LOCKDOWN_PORT: u16 = 62078;
const LOOPBACK_VPN_IP: Ipv4Addr = Ipv4Addr::new(10, 7, 0, 1);
const BRIDGE100_FALLBACK_IP: Ipv4Addr = Ipv4Addr::new(172, 20, 10, 1);

const PING_INTERVAL: Duration = Duration::from_secs(10);
const PONG_TIMEOUT: Duration = Duration::from_secs(15);
const NET_CHANGE_PROBE_TIMEOUT: Duration = Duration::from_millis(450);
const HOT_PROMOTE_INTERVAL: Duration = Duration::from_secs(5);
const LOCAL_POOL_MAX_IDLE: usize = 4;

const AUTH_EXPIRED_ERROR: &str = "HTTP 401: session expired";

#[derive(Debug, Deserialize)]
struct AgentActivity {
    state: String,
    #[serde(default)]
    summary: String,
    #[serde(default)]
    action: String,
    #[serde(rename = "targetApp", default)]
    target_app: String,
    #[serde(default)]
    ts: u64,
}

impl Default for AgentActivity {
    fn default() -> Self {
        Self {
            state: "idle".into(),
            summary: String::new(),
            action: String::new(),
            target_app: String::new(),
            ts: 0,
        }
    }
}

#[derive(Default)]
struct Metrics {
    agent: Mutex<AgentActivity>,
    agent_seq: AtomicU64,
    auth_expired: AtomicBool,
    state: Mutex<String>,
    transport: Mutex<String>,
    last_error: Mutex<String>,
    wda_ready: AtomicBool,
    wda_authorized: AtomicBool,
    ws_connected: AtomicBool,
    frames_sent: AtomicU64,
    bytes_sent: AtomicU64,
    syslog_lines: AtomicU64,
    http_proxied: AtomicU64,
    reconnect_count: AtomicU64,
    ewma_rtt_ms: AtomicU64,
    last_write_ms: AtomicU64,
    started_at: Mutex<Option<Instant>>,
}

#[derive(Debug, Clone, Copy, PartialEq)]
struct AdaptiveProfile {
    target_fps: u32,
    max_dim: u32,
    quality: f32,
}

fn compute_adaptive_profile(connected: bool, ewma_rtt_ms: u64, last_write_ms: u64) -> AdaptiveProfile {
    if !connected {
        return AdaptiveProfile {
            target_fps: 1,
            max_dim: 480,
            quality: 0.35,
        };
    }
    if last_write_ms > 600 || ewma_rtt_ms >= 900 {
        AdaptiveProfile {
            target_fps: 1,
            max_dim: 480,
            quality: 0.35,
        }
    } else if ewma_rtt_ms >= 350 || last_write_ms > 250 {
        AdaptiveProfile {
            target_fps: 2,
            max_dim: 560,
            quality: 0.42,
        }
    } else if ewma_rtt_ms >= 120 || last_write_ms > 100 {
        AdaptiveProfile {
            target_fps: 6,
            max_dim: 720,
            quality: 0.50,
        }
    } else {
        AdaptiveProfile {
            target_fps: 15,
            max_dim: 960,
            quality: 0.65,
        }
    }
}

impl Metrics {
    fn new() -> Self {
        Self {
            state: Mutex::new("idle".into()),
            transport: Mutex::new("none".into()),
            last_error: Mutex::new(String::new()),
            ..Default::default()
        }
    }

    fn set_agent(&self, activity: AgentActivity) {
        let mut agent = self.agent.lock().unwrap_or_else(|e| e.into_inner());
        *agent = activity;
        self.agent_seq.fetch_add(1, Ordering::Relaxed);
    }

    fn set_state(&self, s: &str) {
        if let Ok(mut g) = self.state.lock() {
            *g = s.to_string();
        }
    }

    fn set_transport(&self, s: &str) {
        if let Ok(mut g) = self.transport.lock() {
            *g = s.to_string();
        }
    }

    fn set_error(&self, e: impl Into<String>) {
        if let Ok(mut g) = self.last_error.lock() {
            *g = e.into();
        }
    }

    fn record_rtt_ms(&self, sample: u64) {
        let prev = self.ewma_rtt_ms.load(Ordering::Relaxed);
        let next = if prev == 0 {
            sample
        } else {
            (prev * 3 + sample) / 4
        };
        self.ewma_rtt_ms.store(next, Ordering::Relaxed);
    }

    fn adaptive(&self) -> AdaptiveProfile {
        compute_adaptive_profile(
            self.ws_connected.load(Ordering::Relaxed),
            self.ewma_rtt_ms.load(Ordering::Relaxed),
            self.last_write_ms.load(Ordering::Relaxed),
        )
    }

    fn snapshot_json(&self) -> String {
        let state = self.state.lock().map(|g| g.clone()).unwrap_or_default();
        let transport = self.transport.lock().map(|g| g.clone()).unwrap_or_default();
        let last_error = self.last_error.lock().map(|g| g.clone()).unwrap_or_default();
        let uptime_sec = self
            .started_at
            .lock()
            .ok()
            .and_then(|g| g.map(|i| i.elapsed().as_secs()))
            .unwrap_or(0);
        let ws = self.ws_connected.load(Ordering::Relaxed);
        let ap = self.adaptive();
        // Local WDA diagnostics can change while the socket waits for credentials.
        let expired = self.auth_expired.load(Ordering::Acquire);
        let agent = self.agent.lock().unwrap_or_else(|e| e.into_inner());
        json!({
            "agent_state": agent.state,
            "agent_summary": agent.summary,
            "agent_action": agent.action,
            "agent_target_app": agent.target_app,
            "agent_updated_ms": agent.ts,
            "agent_seq": self.agent_seq.load(Ordering::Relaxed),
            "state": if expired { "auth_expired" } else { &state },
            "transport": transport,
            "wda_ready": self.wda_ready.load(Ordering::Relaxed),
            "wda_authorized": self.wda_authorized.load(Ordering::Relaxed),
            "gateway_connected": ws,
            "ws_connected": ws,
            "frames_sent": self.frames_sent.load(Ordering::Relaxed),
            "bytes_sent": self.bytes_sent.load(Ordering::Relaxed),
            "syslog_lines": self.syslog_lines.load(Ordering::Relaxed),
            "http_proxied": self.http_proxied.load(Ordering::Relaxed),
            "reconnect_count": self.reconnect_count.load(Ordering::Relaxed),
            "ewma_rtt_ms": self.ewma_rtt_ms.load(Ordering::Relaxed),
            "last_write_ms": self.last_write_ms.load(Ordering::Relaxed),
            "target_fps": ap.target_fps,
            "max_dim": ap.max_dim,
            "quality": ap.quality,
            "uptime_sec": uptime_sec,
            "last_error": if expired { AUTH_EXPIRED_ERROR } else { &last_error },
        })
        .to_string()
    }
}

struct SessionConfig {
    pairing_path: Option<String>,
    ddi_dir: Option<String>,
    runner_bundle_id: String,
    gateway_wss_url: String,
}

struct ActiveSession {
    cancel_tx: watch::Sender<bool>,
    latest_frame_tx: watch::Sender<Option<Arc<Vec<u8>>>>,
    jwt: Arc<Mutex<String>>,
    net_notify: Arc<Notify>,
    net_gen: Arc<AtomicU64>,
    net_tx: watch::Sender<u64>,
    thread: Option<std::thread::JoinHandle<()>>,
}

struct GlobalState {
    metrics: Arc<Metrics>,
    session: Mutex<Option<ActiveSession>>,
}

fn global() -> &'static GlobalState {
    static STATE: OnceLock<GlobalState> = OnceLock::new();
    STATE.get_or_init(|| GlobalState {
        metrics: Arc::new(Metrics::new()),
        session: Mutex::new(None),
    })
}

#[derive(Debug, Deserialize)]
#[serde(tag = "type")]
enum GatewayMsg {
    #[serde(rename = "agent_state")]
    AgentState(AgentActivity),
    #[serde(rename = "http_req")]
    HttpReq {
        id: String,
        method: String,
        path: String,
        #[serde(default)]
        headers: Vec<(String, String)>,
        #[serde(default)]
        body_b64: String,
    },
    #[serde(rename = "stop")]
    Stop,
    #[serde(rename = "ping")]
    Ping { ts: Option<u64> },
    #[serde(rename = "pong")]
    Pong { ts: Option<u64> },
    #[serde(other)]
    Unknown,
}

#[derive(Debug, Serialize)]
struct HttpRespMsg {
    #[serde(rename = "type")]
    kind: &'static str,
    id: String,
    status: u16,
    headers: Vec<(String, String)>,
    body_b64: String,
}

/// Encodes a 16-byte little-endian binary frame header + raw JPEG/H.264 bytes:
/// `[u8 magic='T', u8 version=1, u8 kind (1=jpeg,2=h264), u8 flags, u32 width, u32 height, u32 reserved]`
pub fn encode_binary_frame(kind: u8, width: u32, height: u32, payload: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(16 + payload.len());
    out.push(b'T');
    out.push(1u8);
    out.push(kind);
    out.push(0u8);
    out.extend_from_slice(&width.to_le_bytes());
    out.extend_from_slice(&height.to_le_bytes());
    out.extend_from_slice(&0u32.to_le_bytes());
    out.extend_from_slice(payload);
    out
}

fn cstr_to_opt_string(ptr: *const c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    let s = unsafe { CStr::from_ptr(ptr) }.to_str().ok()?.trim();
    if s.is_empty() {
        None
    } else {
        Some(s.to_string())
    }
}

fn to_c_string(s: String) -> *mut c_char {
    CString::new(s)
        .unwrap_or_else(|_| CString::new("{}").expect("static json"))
        .into_raw()
}

fn now_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn backoff_with_jitter_ms(attempt: u32) -> u64 {
    let base: u64 = match attempt {
        0 => 0,
        1 => 100,
        2 => 250,
        3 => 500,
        4 => 1000,
        5 => 2000,
        _ => 5000,
    };
    if base == 0 {
        return 0;
    }
    let span = base / 5; // +/- 20%
    let seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos() as u64)
        .unwrap_or(0);
    let delta = seed % (span * 2 + 1);
    (base - span).saturating_add(delta)
}

// ============================================================================
// Clean-room POSIX interface enumeration (getifaddrs) & dual-stack lo0 sockets
// ============================================================================

#[derive(Debug, Clone, Serialize)]
struct IfaceInfo {
    name: String,
    flags: Vec<String>,
    is_running: bool,
    is_loopback: bool,
    is_p2p: bool,
    ipv4: Vec<String>,
    ipv6: Vec<String>,
}

fn enumerate_up_interfaces() -> Vec<IfaceInfo> {
    use std::collections::BTreeMap;
    let mut map: BTreeMap<String, IfaceInfo> = BTreeMap::new();
    let mut ifa_head: *mut libc::ifaddrs = std::ptr::null_mut();
    let rc = unsafe { libc::getifaddrs(&mut ifa_head) };
    if rc != 0 || ifa_head.is_null() {
        return Vec::new();
    }
    let mut cur = ifa_head;
    while !cur.is_null() {
        unsafe {
            let ifa = &*cur;
            if !ifa.ifa_name.is_null() && !ifa.ifa_addr.is_null() {
                let raw_flags = ifa.ifa_flags as i32;
                if (raw_flags & libc::IFF_UP) != 0 {
                    let name = CStr::from_ptr(ifa.ifa_name).to_string_lossy().into_owned();
                    let entry = map.entry(name.clone()).or_insert_with(|| {
                        let mut fl = Vec::new();
                        fl.push("UP".into());
                        if (raw_flags & libc::IFF_RUNNING) != 0 {
                            fl.push("RUNNING".into());
                        }
                        if (raw_flags & libc::IFF_LOOPBACK) != 0 {
                            fl.push("LOOPBACK".into());
                        }
                        if (raw_flags & libc::IFF_POINTOPOINT) != 0 {
                            fl.push("P2P".into());
                        }
                        if (raw_flags & libc::IFF_BROADCAST) != 0 {
                            fl.push("BROADCAST".into());
                        }
                        IfaceInfo {
                            name,
                            flags: fl,
                            is_running: (raw_flags & libc::IFF_RUNNING) != 0,
                            is_loopback: (raw_flags & libc::IFF_LOOPBACK) != 0,
                            is_p2p: (raw_flags & libc::IFF_POINTOPOINT) != 0,
                            ipv4: Vec::new(),
                            ipv6: Vec::new(),
                        }
                    });
                    let fam = (*ifa.ifa_addr).sa_family as i32;
                    if fam == libc::AF_INET {
                        let sin = &*(ifa.ifa_addr as *const libc::sockaddr_in);
                        let ip = Ipv4Addr::from(sin.sin_addr.s_addr.to_ne_bytes()).to_string();
                        if !entry.ipv4.contains(&ip) {
                            entry.ipv4.push(ip);
                        }
                    } else if fam == libc::AF_INET6 {
                        let sin6 = &*(ifa.ifa_addr as *const libc::sockaddr_in6);
                        let ip = Ipv6Addr::from(sin6.sin6_addr.s6_addr).to_string();
                        if !entry.ipv6.contains(&ip) {
                            entry.ipv6.push(ip);
                        }
                    }
                }
            }
            cur = ifa.ifa_next;
        }
    }
    unsafe { libc::freeifaddrs(ifa_head) };
    map.into_values().collect()
}

fn connect_with_timeout_fd(
    fd: libc::c_int,
    addr: *const libc::sockaddr,
    addrlen: libc::socklen_t,
    timeout_ms: i32,
) -> Result<(), String> {
    unsafe {
        let flags = libc::fcntl(fd, libc::F_GETFL, 0);
        if flags >= 0 {
            libc::fcntl(fd, libc::F_SETFL, flags | libc::O_NONBLOCK);
        }
        let rc = libc::connect(fd, addr, addrlen);
        if rc == 0 {
            if flags >= 0 {
                libc::fcntl(fd, libc::F_SETFL, flags);
            }
            return Ok(());
        }
        let err = std::io::Error::last_os_error();
        if err.raw_os_error() != Some(libc::EINPROGRESS) {
            return Err(err.to_string());
        }
        let mut pfd = libc::pollfd {
            fd,
            events: libc::POLLOUT,
            revents: 0,
        };
        let pr = libc::poll(&mut pfd, 1, timeout_ms);
        if pr <= 0 {
            return Err(if pr == 0 {
                "timeout".into()
            } else {
                std::io::Error::last_os_error().to_string()
            });
        }
        let mut so_err: libc::c_int = 0;
        let mut len = std::mem::size_of::<libc::c_int>() as libc::socklen_t;
        if libc::getsockopt(
            fd,
            libc::SOL_SOCKET,
            libc::SO_ERROR,
            (&mut so_err as *mut libc::c_int).cast(),
            &mut len,
        ) < 0
        {
            return Err(std::io::Error::last_os_error().to_string());
        }
        if so_err != 0 {
            return Err(std::io::Error::from_raw_os_error(so_err).to_string());
        }
        if flags >= 0 {
            libc::fcntl(fd, libc::F_SETFL, flags);
        }
        Ok(())
    }
}

/// Clean-room dual-stack AF_INET6 socket bound to `lo0` via `IPV6_BOUND_IF`,
/// targeting the IPv4-mapped address `::ffff:<ipv4>:<port>`, with optional source IPv4 bind.
fn open_lo0_mapped_v6_stream_from(
    src_ipv4: Option<Ipv4Addr>,
    ipv4: Ipv4Addr,
    port: u16,
    timeout_ms: i32,
) -> Result<std::net::TcpStream, String> {
    let lo_name = CString::new("lo0").map_err(|e| e.to_string())?;
    let if_idx = unsafe { libc::if_nametoindex(lo_name.as_ptr()) };
    if if_idx == 0 {
        return Err("if_nametoindex(lo0) returned 0".into());
    }
    let fd = unsafe { libc::socket(libc::AF_INET6, libc::SOCK_STREAM, libc::IPPROTO_TCP) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    unsafe {
        let zero: libc::c_int = 0;
        libc::setsockopt(
            fd,
            libc::IPPROTO_IPV6,
            libc::IPV6_V6ONLY,
            (&zero as *const libc::c_int).cast(),
            std::mem::size_of::<libc::c_int>() as libc::socklen_t,
        );
        #[cfg(target_vendor = "apple")]
        {
            const IPV6_BOUND_IF: libc::c_int = 125;
            if libc::setsockopt(
                fd,
                libc::IPPROTO_IPV6,
                IPV6_BOUND_IF,
                (&if_idx as *const libc::c_uint).cast(),
                std::mem::size_of::<libc::c_uint>() as libc::socklen_t,
            ) < 0
            {
                let e = std::io::Error::last_os_error().to_string();
                libc::close(fd);
                return Err(format!("setsockopt IPV6_BOUND_IF failed: {e}"));
            }
        }
        if let Some(src) = src_ipv4 {
            let src_v6 = src.to_ipv6_mapped();
            let mut sraw: libc::sockaddr_in6 = std::mem::zeroed();
            #[cfg(target_vendor = "apple")]
            {
                sraw.sin6_len = std::mem::size_of::<libc::sockaddr_in6>() as u8;
            }
            sraw.sin6_family = libc::AF_INET6 as libc::sa_family_t;
            sraw.sin6_port = 0;
            sraw.sin6_addr.s6_addr = src_v6.octets();
            if libc::bind(
                fd,
                (&sraw as *const libc::sockaddr_in6).cast(),
                std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
            ) < 0
            {
                let e = std::io::Error::last_os_error().to_string();
                libc::close(fd);
                return Err(format!("bind(::ffff:{src}) failed: {e}"));
            }
        }
    }
    let v6 = ipv4.to_ipv6_mapped();
    let sa = SocketAddrV6::new(v6, port, 0, 0);
    let mut raw: libc::sockaddr_in6 = unsafe { std::mem::zeroed() };
    #[cfg(target_vendor = "apple")]
    {
        raw.sin6_len = std::mem::size_of::<libc::sockaddr_in6>() as u8;
    }
    raw.sin6_family = libc::AF_INET6 as libc::sa_family_t;
    raw.sin6_port = port.to_be();
    raw.sin6_addr.s6_addr = sa.ip().octets();
    if let Err(e) = connect_with_timeout_fd(
        fd,
        (&raw as *const libc::sockaddr_in6).cast(),
        std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
        timeout_ms,
    ) {
        unsafe { libc::close(fd) };
        return Err(e);
    }
    let stream = unsafe { std::net::TcpStream::from_raw_fd(fd) };
    let _ = stream.set_nonblocking(true);
    Ok(stream)
}

fn open_lo0_mapped_v6_stream(
    ipv4: Ipv4Addr,
    port: u16,
    timeout_ms: i32,
) -> Result<std::net::TcpStream, String> {
    open_lo0_mapped_v6_stream_from(None, ipv4, port, timeout_ms)
}

fn open_ipv4_stream_from(
    src_ip: Option<Ipv4Addr>,
    ip: Ipv4Addr,
    port: u16,
    timeout_ms: i32,
) -> Result<std::net::TcpStream, String> {
    let fd = unsafe { libc::socket(libc::AF_INET, libc::SOCK_STREAM, libc::IPPROTO_TCP) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    if let Some(src) = src_ip {
        let mut sraw: libc::sockaddr_in = unsafe { std::mem::zeroed() };
        #[cfg(target_vendor = "apple")]
        {
            sraw.sin_len = std::mem::size_of::<libc::sockaddr_in>() as u8;
        }
        sraw.sin_family = libc::AF_INET as libc::sa_family_t;
        sraw.sin_port = 0;
        sraw.sin_addr.s_addr = u32::from_ne_bytes(src.octets());
        if unsafe {
            libc::bind(
                fd,
                (&sraw as *const libc::sockaddr_in).cast(),
                std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
            )
        } < 0
        {
            let e = std::io::Error::last_os_error().to_string();
            unsafe { libc::close(fd) };
            return Err(format!("bind({src}) failed: {e}"));
        }
    }
    let sa = SocketAddrV4::new(ip, port);
    let mut raw: libc::sockaddr_in = unsafe { std::mem::zeroed() };
    #[cfg(target_vendor = "apple")]
    {
        raw.sin_len = std::mem::size_of::<libc::sockaddr_in>() as u8;
    }
    raw.sin_family = libc::AF_INET as libc::sa_family_t;
    raw.sin_port = port.to_be();
    raw.sin_addr.s_addr = u32::from_ne_bytes(sa.ip().octets());
    if let Err(e) = connect_with_timeout_fd(
        fd,
        (&raw as *const libc::sockaddr_in).cast(),
        std::mem::size_of::<libc::sockaddr_in>() as libc::socklen_t,
        timeout_ms,
    ) {
        unsafe { libc::close(fd) };
        return Err(e);
    }
    let stream = unsafe { std::net::TcpStream::from_raw_fd(fd) };
    let _ = stream.set_nonblocking(true);
    Ok(stream)
}

fn open_ipv4_stream(ip: Ipv4Addr, port: u16, timeout_ms: i32) -> Result<std::net::TcpStream, String> {
    open_ipv4_stream_from(None, ip, port, timeout_ms)
}

fn open_scoped_v6_stream(
    ip: Ipv6Addr,
    if_name: &str,
    port: u16,
    timeout_ms: i32,
) -> Result<std::net::TcpStream, String> {
    let cname = CString::new(if_name).map_err(|e| e.to_string())?;
    let scope_id = unsafe { libc::if_nametoindex(cname.as_ptr()) };
    if scope_id == 0 {
        return Err(format!("if_nametoindex({if_name}) returned 0"));
    }
    let fd = unsafe { libc::socket(libc::AF_INET6, libc::SOCK_STREAM, libc::IPPROTO_TCP) };
    if fd < 0 {
        return Err(std::io::Error::last_os_error().to_string());
    }
    let mut raw: libc::sockaddr_in6 = unsafe { std::mem::zeroed() };
    #[cfg(target_vendor = "apple")]
    {
        raw.sin6_len = std::mem::size_of::<libc::sockaddr_in6>() as u8;
    }
    raw.sin6_family = libc::AF_INET6 as libc::sa_family_t;
    raw.sin6_port = port.to_be();
    raw.sin6_scope_id = scope_id;
    raw.sin6_addr.s6_addr = ip.octets();
    if let Err(e) = connect_with_timeout_fd(
        fd,
        (&raw as *const libc::sockaddr_in6).cast(),
        std::mem::size_of::<libc::sockaddr_in6>() as libc::socklen_t,
        timeout_ms,
    ) {
        unsafe { libc::close(fd) };
        return Err(e);
    }
    let stream = unsafe { std::net::TcpStream::from_raw_fd(fd) };
    let _ = stream.set_nonblocking(true);
    Ok(stream)
}

#[derive(Debug, Clone)]
enum ProbeTarget {
    Lo0SrcV6Mapped { iface: String, ip: Ipv4Addr, port: u16 },
    Lo0SrcV4 { iface: String, ip: Ipv4Addr, port: u16 },
    Lo0MappedV6 { iface: String, ip: Ipv4Addr, port: u16 },
    DirectV4 { iface: String, ip: Ipv4Addr, port: u16 },
    ScopedV6 { iface: String, ip: Ipv6Addr, port: u16 },
}

#[derive(Debug, Clone, Serialize)]
struct ProbeResult {
    iface: String,
    mode: String,
    addr: String,
    port: u16,
    ok: bool,
    tcp_ok: bool,
    rppairing_ok: Option<bool>,
    rppairing_error: String,
    latency_ms: u64,
    error: String,
}

fn verify_rppairing_stream(std_stream: std::net::TcpStream, timeout_ms: u64) -> Result<(), String> {
    let rt = tokio::runtime::Builder::new_current_thread()
        .enable_io()
        .enable_time()
        .build()
        .map_err(|e| format!("rt: {e}"))?;
    rt.block_on(async move {
        let stream = TcpStream::from_std(std_stream).map_err(|e| e.to_string())?;
        let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), "t3probe");
        match tokio::time::timeout(
            Duration::from_millis(timeout_ms),
            rpc.attempt_pair_verify(),
        )
        .await
        {
            Ok(Ok(_)) => Ok(()),
            Ok(Err(e)) => Err(e.to_string()),
            Err(_) => Err("attemptPairVerify timeout".into()),
        }
    })
}

fn run_probe_target(t: &ProbeTarget, timeout_ms: i32) -> ProbeResult {
    let start = Instant::now();
    let lo = Ipv4Addr::LOCALHOST;
    let (iface, mode, addr, port, res) = match t {
        ProbeTarget::Lo0SrcV6Mapped { iface, ip, port } => (
            iface.clone(),
            "lo0src_v6mapped".to_string(),
            format!("[::ffff:{ip}]"),
            *port,
            open_lo0_mapped_v6_stream_from(Some(lo), *ip, *port, timeout_ms),
        ),
        ProbeTarget::Lo0SrcV4 { iface, ip, port } => (
            iface.clone(),
            "lo0src_v4".to_string(),
            ip.to_string(),
            *port,
            open_ipv4_stream_from(Some(lo), *ip, *port, timeout_ms),
        ),
        ProbeTarget::Lo0MappedV6 { iface, ip, port } => (
            iface.clone(),
            "lo0_v6mapped".to_string(),
            format!("[::ffff:{ip}]"),
            *port,
            open_lo0_mapped_v6_stream(*ip, *port, timeout_ms),
        ),
        ProbeTarget::DirectV4 { iface, ip, port } => (
            iface.clone(),
            "direct_v4".to_string(),
            ip.to_string(),
            *port,
            open_ipv4_stream(*ip, *port, timeout_ms),
        ),
        ProbeTarget::ScopedV6 { iface, ip, port } => (
            iface.clone(),
            "scoped_v6".to_string(),
            format!("[{ip}%{iface}]"),
            *port,
            open_scoped_v6_stream(*ip, iface, *port, timeout_ms),
        ),
    };
    match res {
        Ok(s) => {
            let (rppairing_ok, rppairing_error, ok, error) = if port == RP_PAIRING_PORT {
                match verify_rppairing_stream(s, 700) {
                    Ok(()) => (Some(true), String::new(), true, String::new()),
                    Err(e) => (Some(false), e.clone(), false, format!("rppairing: {e}")),
                }
            } else {
                drop(s);
                (None, String::new(), true, String::new())
            };
            ProbeResult {
                iface,
                mode,
                addr,
                port,
                ok,
                tcp_ok: true,
                rppairing_ok,
                rppairing_error,
                latency_ms: start.elapsed().as_millis() as u64,
                error,
            }
        }
        Err(e) => ProbeResult {
            iface,
            mode,
            addr,
            port,
            ok: false,
            tcp_ok: false,
            rppairing_ok: if port == RP_PAIRING_PORT {
                Some(false)
            } else {
                None
            },
            rppairing_error: String::new(),
            latency_ms: start.elapsed().as_millis() as u64,
            error: e,
        },
    }
}

fn probe_all_interfaces_json() -> String {
    let ifaces = enumerate_up_interfaces();
    let mut targets = Vec::new();
    // Always probe loopback VPN (10.7.0.1) FIRST — only on-device path where nw_path_is_local == false
    targets.push(ProbeTarget::DirectV4 {
        iface: "loopback_vpn".into(),
        ip: LOOPBACK_VPN_IP,
        port: RP_PAIRING_PORT,
    });
    targets.push(ProbeTarget::DirectV4 {
        iface: "loopback_vpn".into(),
        ip: LOOPBACK_VPN_IP,
        port: LOCKDOWN_PORT,
    });
    targets.push(ProbeTarget::DirectV4 {
        iface: "wda_local".into(),
        ip: Ipv4Addr::LOCALHOST,
        port: DEFAULT_WDA_PORT,
    });
    for inf in &ifaces {
        for ip_s in &inf.ipv4 {
            if let Ok(ip) = ip_s.parse::<Ipv4Addr>() {
                for port in [RP_PAIRING_PORT, LOCKDOWN_PORT] {
                    if !inf.is_loopback {
                        if !inf.is_p2p && !inf.name.starts_with("pdp_ip") {
                            targets.push(ProbeTarget::Lo0SrcV6Mapped {
                                iface: inf.name.clone(),
                                ip,
                                port,
                            });
                            targets.push(ProbeTarget::Lo0SrcV4 {
                                iface: inf.name.clone(),
                                ip,
                                port,
                            });
                        }
                        targets.push(ProbeTarget::Lo0MappedV6 {
                            iface: inf.name.clone(),
                            ip,
                            port,
                        });
                    }
                    targets.push(ProbeTarget::DirectV4 {
                        iface: inf.name.clone(),
                        ip,
                        port,
                    });
                }
            }
        }
        for ip6_s in &inf.ipv6 {
            if let Ok(ip6) = ip6_s.parse::<Ipv6Addr>() {
                let seg0 = ip6.segments()[0];
                if (seg0 & 0xFFC0) == 0xFE80 {
                    for port in [RP_PAIRING_PORT, LOCKDOWN_PORT] {
                        targets.push(ProbeTarget::ScopedV6 {
                            iface: inf.name.clone(),
                            ip: ip6,
                            port,
                        });
                    }
                }
            }
        }
    }

    let results: Vec<ProbeResult> = std::thread::scope(|s| {
        let handles: Vec<_> = targets
            .iter()
            .map(|t| s.spawn(move || run_probe_target(t, 600)))
            .collect();
        handles.into_iter().filter_map(|h| h.join().ok()).collect()
    });

    let b49 = results
        .iter()
        .any(|r| r.ok && r.port == RP_PAIRING_PORT && r.iface.starts_with("bridge"));
    let b62 = results
        .iter()
        .any(|r| r.ok && r.port == LOCKDOWN_PORT && r.iface.starts_with("bridge"));
    let e49 = results
        .iter()
        .any(|r| r.ok && r.port == RP_PAIRING_PORT && r.iface == "en0");
    let l49 = results
        .iter()
        .any(|r| r.ok && r.port == RP_PAIRING_PORT && r.iface == "loopback_vpn");
    let l62 = results
        .iter()
        .any(|r| r.ok && r.port == LOCKDOWN_PORT && r.iface == "loopback_vpn");
    let w81 = results
        .iter()
        .any(|r| r.ok && r.port == DEFAULT_WDA_PORT && r.iface == "wda_local");
    let best = results
        .iter()
        .find(|r| r.rppairing_ok == Some(true) && r.port == RP_PAIRING_PORT)
        .map(|r| json!({ "iface": r.iface, "mode": r.mode, "addr": r.addr, "port": r.port, "latency_ms": r.latency_ms, "rppairing_ok": true }));

    json!({
        "interfaces": ifaces,
        "probes": results,
        "best_candidate": best,
        "bridge100_49152": b49,
        "bridge100_62078": b62,
        "en0_49152": e49,
        "loopback_49152": l49,
        "loopback_62078": l62,
        "wda_8100": w81,
    })
    .to_string()
}

fn probe_all_json() -> String {
    let mut errors = serde_json::Map::new();
    let b49 = match open_lo0_mapped_v6_stream(BRIDGE100_FALLBACK_IP, RP_PAIRING_PORT, 900) {
        Ok(s) => { drop(s); true }
        Err(e) => { errors.insert("bridge100_49152".into(), json!(e)); false }
    };
    let b62 = match open_lo0_mapped_v6_stream(BRIDGE100_FALLBACK_IP, LOCKDOWN_PORT, 900) {
        Ok(s) => { drop(s); true }
        Err(e) => { errors.insert("bridge100_62078".into(), json!(e)); false }
    };
    let l49 = match open_ipv4_stream(LOOPBACK_VPN_IP, RP_PAIRING_PORT, 900) {
        Ok(s) => { drop(s); true }
        Err(e) => { errors.insert("loopback_49152".into(), json!(e)); false }
    };
    let l62 = match open_ipv4_stream(LOOPBACK_VPN_IP, LOCKDOWN_PORT, 900) {
        Ok(s) => { drop(s); true }
        Err(e) => { errors.insert("loopback_62078".into(), json!(e)); false }
    };
    let w81 = match open_ipv4_stream(Ipv4Addr::LOCALHOST, DEFAULT_WDA_PORT, 600) {
        Ok(s) => { drop(s); true }
        Err(e) => { errors.insert("wda_8100".into(), json!(e)); false }
    };
    json!({
        "bridge100_49152": b49,
        "bridge100_62078": b62,
        "loopback_49152": l49,
        "loopback_62078": l62,
        "wda_8100": w81,
        "errors": errors,
    })
    .to_string()
}

// ============================================================================
// Local HTTP/1.1 client (proxies WDA requests to 127.0.0.1:8100)
// ============================================================================

#[derive(Debug, Clone, Default, PartialEq, Eq)]
struct WdaHealth {
    listening: bool,
    ready: bool,
    authorized: bool,
    in_process: bool,
    pid: Option<u64>,
    auth_error: String,
}

fn parse_wda_status_health(body: &[u8]) -> WdaHealth {
    let Ok(val) = serde_json::from_slice::<serde_json::Value>(body) else {
        return WdaHealth {
            listening: true,
            ..Default::default()
        };
    };
    let v = val.get("value").unwrap_or(&val);
    let in_process = v
        .get("inProcess")
        .and_then(|x| x.as_bool())
        .unwrap_or(false);
    let raw_ready = v.get("ready").and_then(|x| x.as_bool()).unwrap_or(false);
    let authorized = if in_process {
        // Fail closed for in-process WDA: older builds hardcoded ready=true without
        // verifying testmanagerd PID authorization (XCTDaemonErrorDomain 41).
        v.get("authorized")
            .and_then(|x| x.as_bool())
            .unwrap_or(false)
    } else {
        v.get("authorized")
            .and_then(|x| x.as_bool())
            .unwrap_or(raw_ready)
    };
    let pid = v.get("pid").and_then(|x| x.as_u64());
    let auth_error = v
        .get("authError")
        .and_then(|x| x.as_str())
        .unwrap_or("")
        .to_string();
    WdaHealth {
        listening: true,
        ready: raw_ready && authorized,
        authorized,
        in_process,
        pid,
        auth_error,
    }
}

struct LocalHttpPool {
    idle: Mutex<Vec<(u16, TcpStream)>>,
}

impl LocalHttpPool {
    fn new() -> Self {
        Self {
            idle: Mutex::new(Vec::with_capacity(LOCAL_POOL_MAX_IDLE)),
        }
    }

    fn take(&self, port: u16) -> Option<TcpStream> {
        let mut guard = self.idle.lock().ok()?;
        let pos = guard.iter().rposition(|(p, _)| *p == port)?;
        Some(guard.swap_remove(pos).1)
    }

    fn put(&self, port: u16, stream: TcpStream) {
        if let Ok(mut guard) = self.idle.lock() {
            if guard.len() >= LOCAL_POOL_MAX_IDLE {
                guard.remove(0);
            }
            guard.push((port, stream));
        }
    }
}

fn local_http_pool() -> &'static LocalHttpPool {
    static POOL: OnceLock<LocalHttpPool> = OnceLock::new();
    POOL.get_or_init(LocalHttpPool::new)
}

async fn connect_local_nodelay(port: u16) -> Result<TcpStream, String> {
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port);
    let stream = tokio::time::timeout(Duration::from_secs(5), TcpStream::connect(addr))
        .await
        .map_err(|_| "connect timeout".to_string())?
        .map_err(|e| format!("connect failed: {e}"))?;
    let _ = stream.set_nodelay(true);
    Ok(stream)
}

async fn check_wda_health(port: u16) -> WdaHealth {
    match tokio::time::timeout(
        Duration::from_millis(2500),
        forward_local_http(port, "GET", "/status", &[], &[]),
    )
    .await
    {
        Ok(Ok((200, _, body))) => parse_wda_status_health(&body),
        Ok(Err(e)) if e.starts_with("connect ") => WdaHealth::default(),
        _ => WdaHealth {
            listening: true,
            ..Default::default()
        },
    }
}

pub async fn forward_local_http(
    port: u16,
    method: &str,
    path: &str,
    headers: &[(String, String)],
    body: &[u8],
) -> Result<(u16, Vec<(String, String)>, Vec<u8>), String> {
    let mut req = format!(
        "{method} {path} HTTP/1.1\r\nHost: 127.0.0.1:{port}\r\nConnection: keep-alive\r\n"
    );
    let mut has_ct = false;
    for (k, v) in headers {
        let lk = k.to_ascii_lowercase();
        if lk == "host" || lk == "connection" || lk == "content-length" || lk == "transfer-encoding"
        {
            continue;
        }
        if lk == "content-type" {
            has_ct = true;
        }
        req.push_str(&format!("{k}: {v}\r\n"));
    }
    if !body.is_empty() && !has_ct {
        req.push_str("Content-Type: application/json\r\n");
    }
    if !body.is_empty() || method == "POST" || method == "PUT" {
        req.push_str(&format!("Content-Length: {}\r\n", body.len()));
    }
    req.push_str("\r\n");

    let pooled = local_http_pool().take(port);
    let mut tried_pooled = pooled.is_some();
    let mut stream = match pooled {
        Some(s) => s,
        None => connect_local_nodelay(port).await?,
    };

    loop {
        let res = send_and_read_local_http(&mut stream, req.as_bytes(), body).await;
        match res {
            Ok((status, resp_headers, resp_body, keep_alive)) => {
                if keep_alive {
                    local_http_pool().put(port, stream);
                }
                return Ok((status, resp_headers, resp_body));
            }
            Err(ref e) if tried_pooled && e != "read timeout" => {
                // Pooled keep-alive socket went stale/EOF; transparently open one fresh socket.
                tried_pooled = false;
                stream = connect_local_nodelay(port).await?;
                continue;
            }
            Err(e) => return Err(e),
        }
    }
}

async fn send_and_read_local_http(
    stream: &mut TcpStream,
    req_head: &[u8],
    body: &[u8],
) -> Result<(u16, Vec<(String, String)>, Vec<u8>, bool), String> {
    stream
        .write_all(req_head)
        .await
        .map_err(|e| format!("write headers failed: {e}"))?;
    if !body.is_empty() {
        stream
            .write_all(body)
            .await
            .map_err(|e| format!("write body failed: {e}"))?;
    }
    stream.flush().await.ok();

    tokio::time::timeout(Duration::from_secs(20), read_http_response(stream))
        .await
        .map_err(|_| "read timeout".to_string())?
}

async fn read_http_response(
    stream: &mut TcpStream,
) -> Result<(u16, Vec<(String, String)>, Vec<u8>, bool), String> {
    const MAX_HEADER_BYTES: usize = 64 * 1024;
    const MAX_BODY_BYTES: usize = 32 * 1024 * 1024;

    let mut raw = Vec::with_capacity(16384);
    let mut tmp = [0u8; 8192];
    let head_end = loop {
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos;
        }
        if raw.len() > MAX_HEADER_BYTES {
            return Err("HTTP response headers too large".to_string());
        }
        let n = stream
            .read(&mut tmp)
            .await
            .map_err(|e| format!("read failed: {e}"))?;
        if n == 0 {
            return Err("eof before HTTP response headers".to_string());
        }
        raw.extend_from_slice(&tmp[..n]);
    };

    let head_str = String::from_utf8_lossy(&raw[..head_end]);
    let mut lines = head_str.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(502);
    let is_http10 = status_line.starts_with("HTTP/1.0");
    let mut resp_headers = Vec::new();
    let mut chunked = false;
    let mut content_len: Option<usize> = None;
    let mut conn_close = is_http10;
    let mut conn_keep_alive = false;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let kt = k.trim();
            let vt = v.trim();
            if kt.eq_ignore_ascii_case("transfer-encoding")
                && vt.to_ascii_lowercase().contains("chunked")
            {
                chunked = true;
            } else if kt.eq_ignore_ascii_case("content-length") {
                if let Ok(cl) = vt.parse::<usize>() {
                    content_len = Some(cl);
                }
            } else if kt.eq_ignore_ascii_case("connection") {
                let lv = vt.to_ascii_lowercase();
                if lv.contains("close") {
                    conn_close = true;
                } else if lv.contains("keep-alive") {
                    conn_keep_alive = true;
                }
            }
            if kt.eq_ignore_ascii_case("content-length")
                || kt.eq_ignore_ascii_case("transfer-encoding")
                || kt.eq_ignore_ascii_case("connection")
            {
                continue;
            }
            resp_headers.push((kt.to_string(), vt.to_string()));
        }
    }
    let can_keep_alive = !conn_close && (!is_http10 || conn_keep_alive);
    let body_start = head_end + 4;

    if status == 204 || status == 304 || (100..200).contains(&status) {
        let exact = raw.len() == body_start;
        return Ok((status, resp_headers, Vec::new(), can_keep_alive && exact));
    }

    if chunked {
        loop {
            if let Some((body, consumed)) = try_decode_chunked(&raw[body_start..]) {
                let exact = body_start + consumed == raw.len();
                return Ok((status, resp_headers, body, can_keep_alive && exact));
            }
            if raw.len() > MAX_BODY_BYTES {
                return Err("chunked HTTP response too large".to_string());
            }
            let n = stream
                .read(&mut tmp)
                .await
                .map_err(|e| format!("read failed: {e}"))?;
            if n == 0 {
                return Err("eof during chunked HTTP body".to_string());
            }
            raw.extend_from_slice(&tmp[..n]);
        }
    }

    if let Some(cl) = content_len {
        if cl > MAX_BODY_BYTES {
            return Err("HTTP response body too large".to_string());
        }
        let target = body_start + cl;
        while raw.len() < target {
            let n = stream
                .read(&mut tmp)
                .await
                .map_err(|e| format!("read failed: {e}"))?;
            if n == 0 {
                return Err("eof during HTTP body".to_string());
            }
            raw.extend_from_slice(&tmp[..n]);
        }
        let exact = raw.len() == target;
        let body = raw[body_start..target].to_vec();
        return Ok((status, resp_headers, body, can_keep_alive && exact));
    }

    stream
        .read_to_end(&mut raw)
        .await
        .map_err(|e| format!("read failed: {e}"))?;
    Ok((status, resp_headers, raw[body_start..].to_vec(), false))
}

fn try_decode_chunked(data: &[u8]) -> Option<(Vec<u8>, usize)> {
    let mut out = Vec::new();
    let mut offset = 0usize;
    loop {
        let rest = &data[offset..];
        let pos = rest.windows(2).position(|w| w == b"\r\n")?;
        let len_str = std::str::from_utf8(&rest[..pos]).ok()?;
        let hex = len_str.split(';').next().unwrap_or("").trim();
        let len = usize::from_str_radix(hex, 16).ok()?;
        offset += pos + 2;
        if len == 0 {
            // Expect trailing CRLF (or optional trailers ending with CRLFCRLF).
            if data[offset..].starts_with(b"\r\n") {
                return Some((out, offset + 2));
            }
            let end_pos = data[offset..].windows(4).position(|w| w == b"\r\n\r\n")?;
            return Some((out, offset + end_pos + 4));
        }
        if data.len() < offset + len + 2 {
            return None;
        }
        out.extend_from_slice(&data[offset..offset + len]);
        offset += len + 2;
    }
}

#[cfg(test)]
fn parse_http_response(raw: &[u8]) -> Result<(u16, Vec<(String, String)>, Vec<u8>), String> {
    let sep = b"\r\n\r\n";
    let head_end = raw
        .windows(4)
        .position(|w| w == sep)
        .ok_or_else(|| "malformed HTTP response".to_string())?;
    let head_str = String::from_utf8_lossy(&raw[..head_end]);
    let mut lines = head_str.split("\r\n");
    let status_line = lines.next().unwrap_or("");
    let status: u16 = status_line
        .split_whitespace()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(502);
    let mut resp_headers = Vec::new();
    let mut chunked = false;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let kt = k.trim();
            let vt = v.trim();
            if kt.eq_ignore_ascii_case("transfer-encoding")
                && vt.to_ascii_lowercase().contains("chunked")
            {
                chunked = true;
            }
            if kt.eq_ignore_ascii_case("content-length")
                || kt.eq_ignore_ascii_case("transfer-encoding")
                || kt.eq_ignore_ascii_case("connection")
            {
                continue;
            }
            resp_headers.push((kt.to_string(), vt.to_string()));
        }
    }
    let body_raw = &raw[head_end + 4..];
    let body = if chunked {
        decode_chunked(body_raw)
    } else {
        body_raw.to_vec()
    };
    Ok((status, resp_headers, body))
}

#[cfg(test)]
fn decode_chunked(mut data: &[u8]) -> Vec<u8> {
    let mut out = Vec::with_capacity(data.len());
    while let Some(pos) = data.windows(2).position(|w| w == b"\r\n") {
        let len_str = String::from_utf8_lossy(&data[..pos]);
        let hex = len_str.split(';').next().unwrap_or("").trim();
        let Ok(len) = usize::from_str_radix(hex, 16) else { break };
        if len == 0 {
            break;
        }
        let start = pos + 2;
        if start + len > data.len() {
            out.extend_from_slice(&data[start..]);
            break;
        }
        out.extend_from_slice(&data[start..start + len]);
        data = if start + len + 2 <= data.len() {
            &data[start + len + 2..]
        } else {
            &[]
        };
    }
    out
}

// ============================================================================
// Local ReplayKit HTTP Ingest (127.0.0.1:18101) with adaptive backpressure
// ============================================================================

async fn run_ingest_server(
    port: u16,
    latest_frame_tx: watch::Sender<Option<Arc<Vec<u8>>>>,
    metrics: Arc<Metrics>,
    mut cancel_rx: watch::Receiver<bool>,
) {
    let addr = SocketAddr::new(IpAddr::V4(Ipv4Addr::LOCALHOST), port);
    let Ok(listener) = TcpListener::bind(addr).await else { return };
    loop {
        tokio::select! {
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() { break; }
            }
            accepted = listener.accept() => {
                let Ok((stream, _)) = accepted else { continue };
                let _ = stream.set_nodelay(true);
                let tx = latest_frame_tx.clone();
                let m = metrics.clone();
                tokio::spawn(async move {
                    let _ = handle_ingest_conn(stream, tx, m).await;
                });
            }
        }
    }
}

async fn handle_ingest_conn(
    mut stream: TcpStream,
    latest_frame_tx: watch::Sender<Option<Arc<Vec<u8>>>>,
    metrics: Arc<Metrics>,
) -> Result<(), ()> {
    let mut reader = BufReader::new(&mut stream);
    let mut line = String::new();
    let mut path = String::new();
    let mut content_len: usize = 0;
    let mut width: u32 = 0;
    let mut height: u32 = 0;
    let mut kind: u8 = 1;

    if reader.read_line(&mut line).await.map_err(|_| ())? == 0 {
        return Ok(());
    }
    if let Some(p) = line.split_whitespace().nth(1) {
        path = p.to_string();
    }
    loop {
        line.clear();
        if reader.read_line(&mut line).await.map_err(|_| ())? == 0 {
            break;
        }
        let trimmed = line.trim_end_matches(|c| c == '\r' || c == '\n');
        if trimmed.is_empty() {
            break;
        }
        if let Some((k, v)) = trimmed.split_once(':') {
            let kt = k.trim().to_ascii_lowercase();
            let vt = v.trim();
            match kt.as_str() {
                "content-length" => content_len = vt.parse().unwrap_or(0),
                "x-frame-width" => width = vt.parse().unwrap_or(0),
                "x-frame-height" => height = vt.parse().unwrap_or(0),
                "content-type" if vt.contains("octet-stream") || vt.contains("h264") => kind = 2,
                _ => {}
            }
        }
    }
    if path.starts_with("/frame") && content_len > 0 && content_len <= 16 * 1024 * 1024 {
        let mut payload = vec![0u8; content_len];
        reader.read_exact(&mut payload).await.map_err(|_| ())?;
        let pkt = encode_binary_frame(kind, width, height, &payload);
        // 1-slot overwrite queue: stale frames are always dropped (zero bufferbloat!)
        let _ = latest_frame_tx.send(Some(Arc::new(pkt)));
    }
    let connected = if metrics.ws_connected.load(Ordering::Relaxed) { 1 } else { 0 };
    let ap = metrics.adaptive();
    let resp = format!(
        "HTTP/1.1 204 No Content\r\nX-Bridge-Connected: {connected}\r\nX-Bridge-Target-FPS: {}\r\nX-Bridge-Max-Dim: {}\r\nX-Bridge-Quality: {:.2}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n",
        ap.target_fps, ap.max_dim, ap.quality
    );
    let _ = stream.write_all(resp.as_bytes()).await;
    Ok(())
}

// ============================================================================
// Universal L0-L4 rppairing transport ladder (bridge* -> en0 -> 10.7.0.1)
// ============================================================================

#[derive(Debug, Clone)]
enum DialCandidate {
    BridgeV6Mapped(Ipv4Addr),
    BridgeFromLo0V6(Ipv4Addr),
    En0FromLo0V6(Ipv4Addr),
    En0FromLoopbackV4(Ipv4Addr),
    En0V6Mapped(Ipv4Addr),
    En0DirectV4(Ipv4Addr),
    UtunV6Mapped(String, Ipv4Addr),
    UtunDirectV4(String, Ipv4Addr),
    LinkLocalV6(String, Ipv6Addr),
    LoopbackVpn(Ipv4Addr),
}

impl DialCandidate {
    fn transport_name(&self) -> &'static str {
        match self {
            DialCandidate::BridgeV6Mapped(_) | DialCandidate::BridgeFromLo0V6(_) => "bridge100",
            DialCandidate::En0FromLo0V6(_)
            | DialCandidate::En0FromLoopbackV4(_)
            | DialCandidate::En0V6Mapped(_)
            | DialCandidate::En0DirectV4(_) => "en0_wifi",
            DialCandidate::UtunV6Mapped(_, _) | DialCandidate::UtunDirectV4(_, _) => "utun_ipv4",
            DialCandidate::LinkLocalV6(_, _) => "link_local_v6",
            DialCandidate::LoopbackVpn(_) => "loopback",
        }
    }

    fn label(&self) -> String {
        match self {
            DialCandidate::BridgeV6Mapped(ip) => format!("bridge_v6mapped({ip})"),
            DialCandidate::BridgeFromLo0V6(ip) => format!("bridge_lo0src_v6({ip})"),
            DialCandidate::En0FromLo0V6(ip) => format!("en0_lo0src_v6({ip})"),
            DialCandidate::En0FromLoopbackV4(ip) => format!("en0_lo0src_v4({ip})"),
            DialCandidate::En0V6Mapped(ip) => format!("en0_v6mapped({ip})"),
            DialCandidate::En0DirectV4(ip) => format!("en0_direct_v4({ip})"),
            DialCandidate::UtunV6Mapped(ifn, ip) => format!("{ifn}_v6mapped({ip})"),
            DialCandidate::UtunDirectV4(ifn, ip) => format!("{ifn}_direct_v4({ip})"),
            DialCandidate::LinkLocalV6(ifn, ip6) => format!("{ifn}_llv6({ip6})"),
            DialCandidate::LoopbackVpn(ip) => format!("loopback_vpn({ip})"),
        }
    }

    fn dial(&self, port: u16, timeout_ms: i32) -> Result<std::net::TcpStream, String> {
        let lo = Ipv4Addr::LOCALHOST;
        match self {
            DialCandidate::BridgeV6Mapped(ip)
            | DialCandidate::En0V6Mapped(ip)
            | DialCandidate::UtunV6Mapped(_, ip) => open_lo0_mapped_v6_stream(*ip, port, timeout_ms),
            DialCandidate::BridgeFromLo0V6(ip) | DialCandidate::En0FromLo0V6(ip) => {
                open_lo0_mapped_v6_stream_from(Some(lo), *ip, port, timeout_ms)
            }
            DialCandidate::En0FromLoopbackV4(ip) => {
                open_ipv4_stream_from(Some(lo), *ip, port, timeout_ms)
            }
            DialCandidate::En0DirectV4(ip)
            | DialCandidate::UtunDirectV4(_, ip)
            | DialCandidate::LoopbackVpn(ip) => open_ipv4_stream(*ip, port, timeout_ms),
            DialCandidate::LinkLocalV6(ifname, ip6) => {
                open_scoped_v6_stream(*ip6, ifname, port, timeout_ms)
            }
        }
    }
}

fn build_transport_ladder_from(ifaces: &[IfaceInfo]) -> Vec<DialCandidate> {
    let mut ladder = Vec::new();
    let mut saw_bridge = false;

    // L1: Loopback packet-tunnel VPN (10.7.0.1) FIRST!
    // RemotePairingDevice.framework rejects all local IPs via:
    //   nw_path_is_local(path) || nw_path_uses_interface_type(path, loopback)
    // Only a packet-tunnel loopback peer (10.7.0.1 <-> 10.7.1.1) passes on-device.
    ladder.push(DialCandidate::LoopbackVpn(LOOPBACK_VPN_IP));

    // L2 fallbacks (kept only if attempt_pair_verify() actually succeeds):
    // Any active bridge* IPv4 via AF_INET6 IPV6_BOUND_IF=lo0 (src=127.0.0.1 + unbound)
    for inf in ifaces {
        if inf.name.starts_with("bridge") {
            for ip_s in &inf.ipv4 {
                if let Ok(ip) = ip_s.parse::<Ipv4Addr>() {
                    saw_bridge = true;
                    ladder.push(DialCandidate::BridgeFromLo0V6(ip));
                    ladder.push(DialCandidate::BridgeV6Mapped(ip));
                }
            }
        }
    }
    if !saw_bridge {
        ladder.push(DialCandidate::BridgeFromLo0V6(BRIDGE100_FALLBACK_IP));
        ladder.push(DialCandidate::BridgeV6Mapped(BRIDGE100_FALLBACK_IP));
    }

    // en0 (and any non-loopback, non-P2P, non-cellular running IPv4)
    for inf in ifaces {
        if !inf.is_loopback
            && !inf.is_p2p
            && inf.is_running
            && !inf.name.starts_with("bridge")
            && !inf.name.starts_with("pdp_ip")
        {
            for ip_s in &inf.ipv4 {
                if let Ok(ip) = ip_s.parse::<Ipv4Addr>() {
                    ladder.push(DialCandidate::En0FromLo0V6(ip));
                    ladder.push(DialCandidate::En0FromLoopbackV4(ip));
                    ladder.push(DialCandidate::En0V6Mapped(ip));
                    ladder.push(DialCandidate::En0DirectV4(ip));
                }
            }
        }
    }

    // utun* IPv4 (e.g. Tailscale 100.x.y.z) via lo0-mapped v6, then direct v4
    for inf in ifaces {
        if inf.name.starts_with("utun") && inf.is_running {
            for ip_s in &inf.ipv4 {
                if let Ok(ip) = ip_s.parse::<Ipv4Addr>() {
                    ladder.push(DialCandidate::UtunV6Mapped(inf.name.clone(), ip));
                    ladder.push(DialCandidate::UtunDirectV4(inf.name.clone(), ip));
                }
            }
        }
    }

    // llw* / awdl* scoped link-local IPv6 (fe80::%ifname)
    for inf in ifaces {
        if (inf.name.starts_with("llw") || inf.name.starts_with("awdl")) && inf.is_running {
            for ip6_s in &inf.ipv6 {
                if let Ok(ip6) = ip6_s.parse::<Ipv6Addr>() {
                    if (ip6.segments()[0] & 0xFFC0) == 0xFE80 {
                        ladder.push(DialCandidate::LinkLocalV6(inf.name.clone(), ip6));
                    }
                }
            }
        }
    }

    ladder
}

fn build_transport_ladder() -> Vec<DialCandidate> {
    build_transport_ladder_from(&enumerate_up_interfaces())
}

async fn connect_rppairing_tunnel(
    pairing_path: &str,
    metrics: &Metrics,
) -> Result<(AdapterHandle, RsdHandshake, String), String> {
    let mut pairing_file = RpPairingFile::read_from_file(pairing_path)
        .await
        .map_err(|e| format!("Failed reading pairing file: {e}"))?;

    let candidates = build_transport_ladder();
    let mut verified: Option<(RemotePairingClient<RpPairingSocket<TcpStream>>, DialCandidate)> = None;
    let mut errs = Vec::new();
    for cand in candidates {
        let std_ctrl = match cand.dial(RP_PAIRING_PORT, 900) {
            Ok(s) => s,
            Err(e) => {
                errs.push(format!("{}=dial:{e}", cand.label()));
                continue;
            }
        };
        let ctrl_stream = match TcpStream::from_std(std_ctrl) {
            Ok(s) => s,
            Err(e) => {
                errs.push(format!("{}=tokio:{e}", cand.label()));
                continue;
            }
        };
        let mut rpc = RemotePairingClient::new(RpPairingSocket::new(ctrl_stream), "t3bridge");
        match tokio::time::timeout(Duration::from_millis(1800), rpc.attempt_pair_verify()).await {
            Ok(Ok(_)) => {
                verified = Some((rpc, cand));
                break;
            }
            Ok(Err(e)) => {
                errs.push(format!("{}=verify:{e}", cand.label()));
                continue;
            }
            Err(_) => {
                errs.push(format!("{}=verify:timeout", cand.label()));
                continue;
            }
        }
    }
    let (mut rpc, chosen) = verified.ok_or_else(|| {
        format!(
            "No remotepairingdeviced transport passed pair_verify ({})",
            errs.into_iter().take(16).collect::<Vec<_>>().join("; ")
        )
    })?;
    let transport_name = chosen.transport_name().to_string();
    metrics.set_transport(&transport_name);

    rpc.validate_pairing(&mut pairing_file)
        .await
        .map_err(|e| format!("validate_pairing failed on {}: {e}", chosen.label()))?;
    let tunnel_port = rpc
        .create_tcp_listener()
        .await
        .map_err(|e| format!("create_tcp_listener failed on {}: {e}", chosen.label()))?;

    let std_tun = chosen.dial(tunnel_port, 2500)?;
    let tun_stream = TcpStream::from_std(std_tun).map_err(|e| e.to_string())?;
    let cdt = connect_tls_psk_tunnel_native(tun_stream, rpc.encryption_key())
        .await
        .map_err(|e| format!("TLS-PSK CDTunnel failed: {e}"))?;

    let our_ip: IpAddr = cdt
        .info
        .client_address
        .parse()
        .map_err(|e: std::net::AddrParseError| e.to_string())?;
    let their_ip: IpAddr = cdt
        .info
        .server_address
        .parse()
        .map_err(|e: std::net::AddrParseError| e.to_string())?;
    let rsd_port = cdt.info.server_rsd_port;
    let mtu = cdt.info.mtu as usize;
    let mut adapter = Adapter::new(Box::new(cdt.into_inner()), our_ip, their_ip);
    adapter.set_mss(mtu.min(8192) - 60);
    let mut handle = adapter.to_async_handle();

    let rsd_stream = handle
        .connect_to_service_port(rsd_port)
        .await
        .map_err(|e| format!("RSD connect failed: {e}"))?;
    let handshake = RsdHandshake::new(rsd_stream)
        .await
        .map_err(|e| format!("RSD handshake failed: {e}"))?;

    Ok((handle, handshake, transport_name))
}

async fn try_mount_cached_ddi(
    ddi_dir: &str,
    handle: &mut AdapterHandle,
    handshake: &mut RsdHandshake,
) -> Result<(), String> {
    let dir = Path::new(ddi_dir);
    let dmg_p = dir.join("Image.dmg");
    let tc_p = dir.join("Image.dmg.trustcache");
    let bm_p = dir.join("BuildManifest.plist");
    if !(dmg_p.exists() && tc_p.exists() && bm_p.exists()) {
        return Ok(());
    }
    let unique_chip_id = handshake
        .properties
        .get("UniqueChipID")
        .and_then(|v| v.as_unsigned_integer())
        .ok_or_else(|| "Missing UniqueChipID in RSD properties".to_string())?;
    let image = tokio::fs::read(&dmg_p).await.map_err(|e| e.to_string())?;
    let tc = tokio::fs::read(&tc_p).await.map_err(|e| e.to_string())?;
    let bm = tokio::fs::read(&bm_p).await.map_err(|e| e.to_string())?;
    let mut mounter = ImageMounter::connect_rsd(handle, handshake)
        .await
        .map_err(|e| format!("ImageMounter connect failed: {e}"))?;
    mounter
        .mount_personalized_rsd(handle, handshake, image, tc, &bm, None, unique_chip_id)
        .await
        .map_err(|e| format!("DDI mount failed: {e}"))?;
    Ok(())
}

fn make_hello_msg(metrics: &Metrics) -> Message {
    let transport = metrics
        .transport
        .lock()
        .map(|g| g.clone())
        .unwrap_or_else(|_| "none".into());
    let wda_ready = metrics.wda_ready.load(Ordering::Relaxed);
    let wda_authorized = metrics.wda_authorized.load(Ordering::Relaxed);
    let hello = json!({
        "type": "hello",
        "device": "iPhone",
        "ios": "18.7.8",
        "wdaReady": wda_ready,
        "wdaAuthorized": wda_authorized,
        "transport": transport,
    });
    Message::Text(hello.to_string().into())
}

// ============================================================================
// Decoupled Session Architecture:
//   - local_plane_task: ingest + L0-L4 WDA hot-promoter + RSD syslog_relay
//   - wss_loop: auto-reconnecting outbound WSS w/ 10s ping/15s pong + biased preemption
// ============================================================================

async fn run_local_plane(
    cfg: Arc<SessionConfig>,
    metrics: Arc<Metrics>,
    syslog_tx: mpsc::Sender<String>,
    promo_tx: watch::Sender<u64>,
    net_notify: Arc<Notify>,
    mut cancel_rx: watch::Receiver<bool>,
) {
    let mut rsd_conn: Option<(AdapterHandle, RsdHandshake)> = None;
    let mut pid_auth_guard: Option<(AdapterHandle, RsdHandshake, AuthorizedPidGuard)> = None;
    let mut wda_launched = false;

    loop {
        if *cancel_rx.borrow() {
            break;
        }
        // Inspect GET /status truthfully instead of trusting raw TCP accept().
        // Never mark wda_ready/wda_authorized true when in-process WDA hits
        // XCTDaemonErrorDomain(41): Not authorized for performing UI testing actions.
        let health = check_wda_health(DEFAULT_WDA_PORT).await;
        if health.listening {
            if health.in_process {
                if health.ready && health.authorized {
                    let prev_wda = metrics.wda_ready.swap(true, Ordering::Relaxed);
                    let prev_auth = metrics.wda_authorized.swap(true, Ordering::Relaxed);
                    if !prev_wda || !prev_auth {
                        metrics.set_transport("inproc_wda");
                        metrics.set_error("");
                        if metrics.ws_connected.load(Ordering::Relaxed) {
                            metrics.set_state("connected");
                        }
                        let _ = promo_tx.send(now_ms());
                    }
                } else {
                    let prev_wda = metrics.wda_ready.swap(false, Ordering::Relaxed);
                    let prev_auth = metrics.wda_authorized.swap(false, Ordering::Relaxed);
                    let prev_transport = metrics
                        .transport
                        .lock()
                        .map(|g| g.clone())
                        .unwrap_or_default();
                    metrics.set_transport("inproc_unauth");
                    let err_msg = if !health.auth_error.is_empty() {
                        health.auth_error.clone()
                    } else {
                        "in-process WDA not authorized (XCTDaemonErrorDomain 41)".to_string()
                    };
                    metrics.set_error(err_msg);

                    // Hold a long-lived RSD testmanagerd ctrl channel authorizing this PID
                    // via _IDE_authorizeTestSessionWithProcessID: whenever pairing is present.
                    // Never drop AuthorizedPidGuard while the session runs (dropping revokes auth).
                    if pid_auth_guard.is_none() {
                        if let Some(ref pairing_path) = cfg.pairing_path {
                            let target_pid =
                                health.pid.unwrap_or_else(|| std::process::id() as u64);
                            match connect_rppairing_tunnel(pairing_path, &metrics).await {
                                Ok((mut handle, handshake, _transport)) => {
                                    match XCUITestService::authorize_pid_rsd(
                                        &mut handle,
                                        &handshake,
                                        18,
                                        target_pid,
                                    )
                                    .await
                                    {
                                        Ok(guard) => {
                                            pid_auth_guard = Some((handle, handshake, guard));
                                            // Re-probe /wda/authorize immediately after PID auth.
                                            let _ = tokio::time::timeout(
                                                Duration::from_secs(4),
                                                forward_local_http(
                                                    DEFAULT_WDA_PORT,
                                                    "POST",
                                                    "/wda/authorize",
                                                    &[],
                                                    b"{}",
                                                ),
                                            )
                                            .await;
                                            let recheck = check_wda_health(DEFAULT_WDA_PORT).await;
                                            if recheck.ready && recheck.authorized {
                                                metrics.wda_ready.store(true, Ordering::Relaxed);
                                                metrics
                                                    .wda_authorized
                                                    .store(true, Ordering::Relaxed);
                                                metrics.set_transport("inproc_wda");
                                                metrics.set_error("");
                                            }
                                            let _ = promo_tx.send(now_ms());
                                        }
                                        Err(e) => {
                                            metrics.set_error(format!(
                                                "RSD authorize_pid({target_pid}) failed: {e}"
                                            ));
                                        }
                                    }
                                }
                                Err(e) => {
                                    metrics.set_transport("inproc_unauth");
                                    metrics.set_error(format!(
                                        "inproc WDA unauthorized (41); RSD unavailable: {e}"
                                    ));
                                }
                            }
                        }
                    }

                    if prev_wda || prev_auth || prev_transport != "inproc_unauth" {
                        let _ = promo_tx.send(now_ms());
                    }
                }
            } else {
                // External WDA runner (e.g. launched via xcodebuild/DVT).
                let prev_wda = metrics.wda_ready.swap(health.ready, Ordering::Relaxed);
                let prev_auth = metrics
                    .wda_authorized
                    .swap(health.authorized, Ordering::Relaxed);
                if prev_wda != health.ready || prev_auth != health.authorized {
                    metrics.set_transport("existing_wda");
                    if health.ready {
                        metrics.set_error("");
                    }
                    if metrics.ws_connected.load(Ordering::Relaxed) {
                        metrics.set_state("connected");
                    }
                    let _ = promo_tx.send(now_ms());
                }
            }

            tokio::select! {
                _ = cancel_rx.changed() => {
                    if *cancel_rx.borrow() { break; }
                }
                _ = net_notify.notified() => {}
                _ = tokio::time::sleep(HOT_PROMOTE_INTERVAL) => {}
            }
            continue;
        }

        // Legacy fallback ONLY when 127.0.0.1:8100 is NOT listening (external WDA runner over RSD)
        pid_auth_guard = None;
        metrics.wda_ready.store(false, Ordering::Relaxed);
        metrics.wda_authorized.store(false, Ordering::Relaxed);
        if rsd_conn.is_none() {
            if let Some(ref pairing_path) = cfg.pairing_path {
                match connect_rppairing_tunnel(pairing_path, &metrics).await {
                    Ok((mut handle, mut handshake, _transport)) => {
                        if let Some(ref ddi_dir) = cfg.ddi_dir {
                            if !handshake.services.contains_key("com.apple.dt.testmanagerd.remote")
                            {
                                metrics.set_state("mounting_ddi");
                                if let Err(e) =
                                    try_mount_cached_ddi(ddi_dir, &mut handle, &mut handshake).await
                                {
                                    metrics.set_error(e);
                                }
                            }
                        }

                        // Start RSD syslog_relay stream on the fallback tunnel
                        let mut sl_handle = handle.clone();
                        let mut sl_hs = handshake.clone();
                        let mut sl_cancel = cancel_rx.clone();
                        let sl_tx = syslog_tx.clone();
                        tokio::spawn(async move {
                            if let Ok(mut sl) =
                                SyslogRelayClient::connect_rsd(&mut sl_handle, &mut sl_hs).await
                            {
                                loop {
                                    tokio::select! {
                                        _ = sl_cancel.changed() => {
                                            if *sl_cancel.borrow() { break; }
                                        }
                                        line = sl.next() => {
                                            match line {
                                                Ok(s) => { let _ = sl_tx.try_send(s); }
                                                Err(_) => break,
                                            }
                                        }
                                    }
                                }
                            }
                        });

                        rsd_conn = Some((handle, handshake));
                        if metrics.ws_connected.load(Ordering::Relaxed) {
                            metrics.set_state("connected");
                        }
                        let _ = promo_tx.send(now_ms());
                    }
                    Err(e) => {
                        metrics.set_transport("screen_only");
                        metrics.set_error(e);
                    }
                }
            } else {
                metrics.set_transport("screen_only");
            }
        }

        if let Some((ref mut handle, ref mut handshake)) = rsd_conn {
            if !wda_launched && !cfg.runner_bundle_id.is_empty() {
                wda_launched = true;
                metrics.set_state("launching_wda");
                let bundle_id = cfg.runner_bundle_id.clone();
                if let Ok(mut ip) =
                    InstallationProxyClient::connect_rsd(handle, handshake).await
                {
                    if let Ok(test_cfg) =
                        TestConfig::from_installation_proxy(&mut ip, &bundle_id, None).await
                    {
                        let mut xct_handle = handle.clone();
                        let xct_hs = handshake.clone();
                        tokio::spawn(async move {
                            struct NoopListener;
                            impl XCUITestListener for NoopListener {}
                            let mut listener = NoopListener;
                            let _ = XCUITestService::run_with_rsd(
                                &mut xct_handle,
                                &xct_hs,
                                18,
                                test_cfg,
                                &mut listener,
                                None,
                            )
                            .await;
                        });
                    }
                }
            }
        }

        // Wait 5s OR wake immediately on NWPathMonitor notification
        tokio::select! {
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() { break; }
            }
            _ = net_notify.notified() => {}
            _ = tokio::time::sleep(HOT_PROMOTE_INTERVAL) => {}
        }
    }
}

async fn run_wss_once(
    wss_url: &str,
    jwt: &str,
    metrics: Arc<Metrics>,
    syslog_rx: &mut mpsc::Receiver<String>,
    latest_frame_rx: &mut watch::Receiver<Option<Arc<Vec<u8>>>>,
    promo_rx: &mut watch::Receiver<u64>,
    net_rx: &mut watch::Receiver<u64>,
    cancel_tx: &watch::Sender<bool>,
    cancel_rx: &mut watch::Receiver<bool>,
) -> (bool, bool) {
    let sep = if wss_url.contains('?') { '&' } else { '?' };
    let full_url = format!("{wss_url}{sep}token={jwt}");
    let mut req = match full_url.into_client_request() {
        Ok(r) => r,
        Err(e) => {
            metrics.set_error(format!("Invalid WSS URL: {e}"));
            return (false, false);
        }
    };
    if let Ok(val) = format!("Bearer {jwt}").parse() {
        req.headers_mut().insert(AUTHORIZATION, val);
    }

    // disable_nagle = true sets TCP_NODELAY on the WSS TCP stream for minimum command latency.
    let ws_stream = match tokio::time::timeout(
        Duration::from_secs(10),
        tokio_tungstenite::connect_async_with_config(req, None, true),
    )
    .await
    {
        Ok(Ok((ws, _))) => ws,
        Ok(Err(tokio_tungstenite::tungstenite::Error::Http(response)))
            if response.status().as_u16() == 401 =>
        {
            metrics.set_error(AUTH_EXPIRED_ERROR);
            metrics.set_state("auth_expired");
            metrics.auth_expired.store(true, Ordering::Release);
            let stop = tokio::select! {
                _ = cancel_rx.changed() => true,
                changed = net_rx.changed() => changed.is_err(),
            };
            metrics.auth_expired.store(false, Ordering::Release);
            metrics.set_error("");
            return (stop, !stop);
        }
        Ok(Err(e)) => {
            metrics.set_error(format!("WSS connect failed: {e}"));
            return (false, false);
        }
        Err(_) => {
            metrics.set_error("WSS connect timeout");
            return (false, false);
        }
    };

    metrics.ws_connected.store(true, Ordering::Relaxed);
    metrics.set_state("connected");
    let (mut ws_tx, mut ws_rx) = ws_stream.split();

    // Separate priority queues: control (WDA http_resp, hello, ping/pong) ALWAYS preempts
    // syslog batches, and both ALWAYS preempt the 1-slot ReplayKit video frame channel.
    let (ctrl_tx, mut ctrl_rx) = mpsc::channel::<Message>(128);
    let (log_tx, mut log_rx) = mpsc::channel::<Message>(32);
    let _ = ctrl_tx.send(make_hello_msg(&metrics)).await;

    let mut w_cancel = cancel_rx.clone();
    let mut w_frame_rx = latest_frame_rx.clone();
    let w_metrics = metrics.clone();
    let w_task = tokio::spawn(async move {
        loop {
            tokio::select! {
                biased;
                _ = w_cancel.changed() => {
                    if *w_cancel.borrow() { break; }
                }
                ctrl = ctrl_rx.recv() => {
                    let Some(m) = ctrl else { break };
                    if ws_tx.send(m).await.is_err() { break; }
                }
                log_msg = log_rx.recv() => {
                    if let Some(m) = log_msg {
                        if ws_tx.send(m).await.is_err() { break; }
                    }
                }
                changed = w_frame_rx.changed() => {
                    if changed.is_err() { break; }
                    let frame_opt = w_frame_rx.borrow_and_update().clone();
                    if let Some(bin) = frame_opt {
                        let len = bin.len() as u64;
                        let t0 = Instant::now();
                        if ws_tx.send(Message::Binary(bin.as_ref().clone().into())).await.is_err() {
                            break;
                        }
                        let w_ms = t0.elapsed().as_millis() as u64;
                        w_metrics.last_write_ms.store(w_ms, Ordering::Relaxed);
                        w_metrics.frames_sent.fetch_add(1, Ordering::Relaxed);
                        w_metrics.bytes_sent.fetch_add(len, Ordering::Relaxed);
                    }
                }
            }
        }
        let _ = ws_tx.close().await;
    });

    let mut syslog_batch = Vec::with_capacity(64);
    let mut flush_tick = tokio::time::interval(Duration::from_millis(200));
    let mut ping_tick = tokio::time::interval(PING_INTERVAL);
    ping_tick.tick().await;
    let mut last_pong = Instant::now();
    let mut net_probe_deadline: Option<tokio::time::Instant> = None;
    let mut remote_stop = false;
    let mut net_triggered = false;

    loop {
        tokio::select! {
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() { remote_stop = true; break; }
            }
            _ = promo_rx.changed() => {
                // Re-announce updated wdaReady/transport after hot-promotion
                let _ = ctrl_tx.try_send(make_hello_msg(&metrics));
            }
            Ok(()) = net_rx.changed() => {
                // On Wi-Fi <-> Cellular transition, actively probe immediately instead of
                // waiting 15-25s for the idle ping/pong timeout to catch a half-open zombie.
                let ts = now_ms();
                let ping_json = json!({ "type": "ping", "ts": ts }).to_string();
                if ctrl_tx.try_send(Message::Ping(Vec::new().into())).is_err() {
                    net_triggered = true;
                    break;
                }
                let _ = ctrl_tx.try_send(Message::Text(ping_json.into()));
                net_probe_deadline = Some(tokio::time::Instant::now() + NET_CHANGE_PROBE_TIMEOUT);
            }
            _ = async {
                if let Some(deadline) = net_probe_deadline {
                    tokio::time::sleep_until(deadline).await;
                } else {
                    std::future::pending::<()>().await;
                }
            } => {
                metrics.set_error("Network path switched (immediate reconnect)");
                net_triggered = true;
                break;
            }
            _ = ping_tick.tick() => {
                if last_pong.elapsed() > PONG_TIMEOUT {
                    metrics.set_error("WSS pong timeout (zombie socket killed)");
                    break;
                }
                let ts = now_ms();
                let ping_json = json!({ "type": "ping", "ts": ts }).to_string();
                if ctrl_tx.try_send(Message::Ping(Vec::new().into())).is_err() {
                    break;
                }
                let _ = ctrl_tx.try_send(Message::Text(ping_json.into()));
            }
            _ = flush_tick.tick() => {
                if !syslog_batch.is_empty() {
                    let count = syslog_batch.len() as u64;
                    let batch = std::mem::take(&mut syslog_batch);
                    metrics.syslog_lines.fetch_add(count, Ordering::Relaxed);
                    let msg = json!({ "type": "syslog", "lines": batch }).to_string();
                    let _ = log_tx.try_send(Message::Text(msg.into()));
                }
            }
            line = syslog_rx.recv() => {
                if let Some(s) = line {
                    syslog_batch.push(s);
                    if syslog_batch.len() >= 64 {
                        let count = syslog_batch.len() as u64;
                        let batch = std::mem::take(&mut syslog_batch);
                        metrics.syslog_lines.fetch_add(count, Ordering::Relaxed);
                        let msg = json!({ "type": "syslog", "lines": batch }).to_string();
                        let _ = log_tx.try_send(Message::Text(msg.into()));
                    }
                }
            }
            incoming = ws_rx.next() => {
                match incoming {
                    Some(Ok(Message::Pong(_))) => {
                        last_pong = Instant::now();
                        net_probe_deadline = None;
                    }
                    Some(Ok(Message::Text(txt))) => {
                        last_pong = Instant::now();
                        net_probe_deadline = None;
                        if let Ok(cmd) = serde_json::from_str::<GatewayMsg>(&txt) {
                            match cmd {
                                GatewayMsg::HttpReq { id, method, path, headers, body_b64 } => {
                                    let tx = ctrl_tx.clone();
                                    let m = metrics.clone();
                                    tokio::spawn(async move {
                                        let body = B64.decode(body_b64.as_bytes()).unwrap_or_default();
                                        let (status, rheaders, rbody) = match forward_local_http(
                                            DEFAULT_WDA_PORT,
                                            &method,
                                            &path,
                                            &headers,
                                            &body,
                                        ).await {
                                            Ok(r) => r,
                                            Err(e) => (
                                                502,
                                                vec![("Content-Type".into(), "application/json".into())],
                                                json!({ "error": e }).to_string().into_bytes(),
                                            ),
                                        };
                                        m.http_proxied.fetch_add(1, Ordering::Relaxed);
                                        let resp = HttpRespMsg {
                                            kind: "http_resp",
                                            id,
                                            status,
                                            headers: rheaders,
                                            body_b64: B64.encode(&rbody),
                                        };
                                        if let Ok(s) = serde_json::to_string(&resp) {
                                            let _ = tx.send(Message::Text(s.into())).await;
                                        }
                                    });
                                }
                                GatewayMsg::Ping { ts } => {
                                    let pong = json!({ "type": "pong", "ts": ts.unwrap_or_else(now_ms) }).to_string();
                                    let _ = ctrl_tx.try_send(Message::Text(pong.into()));
                                }
                                GatewayMsg::Pong { ts } => {
                                    if let Some(sent_ms) = ts {
                                        let rtt = now_ms().saturating_sub(sent_ms);
                                        metrics.record_rtt_ms(rtt);
                                    }
                                }
                                GatewayMsg::AgentState(activity) => metrics.set_agent(activity),
                                GatewayMsg::Stop => {
                                    let _ = cancel_tx.send(true);
                                    remote_stop = true;
                                    break;
                                }
                                GatewayMsg::Unknown => {}
                            }
                        }
                    }
                    Some(Ok(Message::Close(_))) | Some(Err(_)) | None => break,
                    _ => {}
                }
            }
        }
    }

    drop(ctrl_tx);
    drop(log_tx);
    let _ = w_task.await;
    metrics.ws_connected.store(false, Ordering::Relaxed);
    // Reconnects replay non-idle activity only, so discard the previous socket's snapshot.
    metrics.set_agent(AgentActivity::default());
    (remote_stop, net_triggered)
}

async fn run_session(
    cfg: Arc<SessionConfig>,
    metrics: Arc<Metrics>,
    jwt: Arc<Mutex<String>>,
    latest_frame_tx: watch::Sender<Option<Arc<Vec<u8>>>>,
    mut latest_frame_rx: watch::Receiver<Option<Arc<Vec<u8>>>>,
    net_notify: Arc<Notify>,
    mut net_rx: watch::Receiver<u64>,
    cancel_tx: watch::Sender<bool>,
    mut cancel_rx: watch::Receiver<bool>,
) {
    metrics.set_state("connecting");
    metrics.set_error("");
    if let Ok(mut g) = metrics.started_at.lock() {
        *g = Some(Instant::now());
    }

    // 1. Local ReplayKit HTTP ingest (survives all WSS drops!)
    let ingest_cancel = cancel_rx.clone();
    let ingest_tx = latest_frame_tx.clone();
    let ingest_metrics = metrics.clone();
    let ingest_task = tokio::spawn(async move {
        run_ingest_server(DEFAULT_INGEST_PORT, ingest_tx, ingest_metrics, ingest_cancel).await;
    });

    // 2. Decoupled local control/telemetry plane (L0-L4 hot-promoter + WDA + syslog_relay)
    let (syslog_tx, mut syslog_rx) = mpsc::channel::<String>(512);
    let (promo_tx, mut promo_rx) = watch::channel(0u64);
    let lp_cfg = cfg.clone();
    let lp_metrics = metrics.clone();
    let lp_cancel = cancel_rx.clone();
    let lp_notify = net_notify.clone();
    let local_task = tokio::spawn(async move {
        run_local_plane(lp_cfg, lp_metrics, syslog_tx, promo_tx, lp_notify, lp_cancel).await;
    });

    // 3. Auto-reconnecting outbound WSS loop (0ms on network switch / first retry, backoff up to 5s)
    let mut attempt: u32 = 0;
    while !*cancel_rx.borrow() {
        // Observe notifications first so rotation racing a handshake cannot be lost.
        let _ = net_rx.borrow_and_update();
        let cur_jwt = jwt.lock().map(|g| g.clone()).unwrap_or_default();
        let connected_start = Instant::now();
        let (stop, net_triggered) = run_wss_once(
            &cfg.gateway_wss_url,
            &cur_jwt,
            metrics.clone(),
            &mut syslog_rx,
            &mut latest_frame_rx,
            &mut promo_rx,
            &mut net_rx,
            &cancel_tx,
            &mut cancel_rx,
        )
        .await;
        if stop || *cancel_rx.borrow() {
            break;
        }
        let saw_net_change = net_triggered || net_rx.has_changed().unwrap_or(false);
        if saw_net_change {
            let _ = net_rx.borrow_and_update();
            attempt = 0;
        } else if connected_start.elapsed() > Duration::from_secs(10) {
            attempt = 0;
        } else {
            attempt = attempt.saturating_add(1);
        }
        metrics.reconnect_count.fetch_add(1, Ordering::Relaxed);
        metrics.set_state("reconnecting");
        if saw_net_change {
            // Immediate 0ms reconnect on Wi-Fi <-> Cellular handoff.
            continue;
        }
        let wait_ms = backoff_with_jitter_ms(attempt);
        if wait_ms == 0 {
            continue;
        }
        tokio::select! {
            _ = cancel_rx.changed() => {
                if *cancel_rx.borrow() { break; }
            }
            Ok(()) = net_rx.changed() => {
                attempt = 0;
            }
            _ = net_notify.notified() => {
                attempt = 0;
            }
            _ = tokio::time::sleep(Duration::from_millis(wait_ms)) => {}
        }
    }

    let _ = cancel_tx.send(true);
    let _ = local_task.await;
    let _ = ingest_task.await;
    metrics.ws_connected.store(false, Ordering::Relaxed);
    metrics.wda_ready.store(false, Ordering::Relaxed);
    metrics.wda_authorized.store(false, Ordering::Relaxed);
    metrics.set_state("idle");
}

// ============================================================================
// C FFI Exports (core/t3bridge_core.h & core/include/t3bridge_core.h)
// ============================================================================

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_free_string(s: *mut c_char) {
    if !s.is_null() {
        unsafe { drop(CString::from_raw(s)) };
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_probe_bridge100() -> *mut c_char {
    to_c_string(probe_all_json())
}

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_probe_all_interfaces() -> *mut c_char {
    to_c_string(probe_all_interfaces_json())
}

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_status_json() -> *mut c_char {
    to_c_string(global().metrics.snapshot_json())
}

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_notify_network_change() {
    if let Ok(guard) = global().session.lock() {
        if let Some(ref sess) = *guard {
            let next_gen = sess.net_gen.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
            let _ = sess.net_tx.send(next_gen);
            sess.net_notify.notify_waiters();
        }
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_update_jwt(jwt_token: *const c_char) -> i32 {
    let Some(new_jwt) = cstr_to_opt_string(jwt_token) else { return -1 };
    let Ok(guard) = global().session.lock() else { return -2 };
    let Some(ref sess) = *guard else { return -3 };
    if let Ok(mut g) = sess.jwt.lock() {
        if *g != new_jwt {
            *g = new_jwt;
            let next_gen = sess.net_gen.fetch_add(1, Ordering::Relaxed).wrapping_add(1);
            let _ = sess.net_tx.send(next_gen);
        }
        0
    } else {
        -4
    }
}

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_push_frame(
    jpeg: *const u8,
    len: usize,
    width: u32,
    height: u32,
    _ts_ms: u64,
) -> i32 {
    if jpeg.is_null() || len == 0 || len > 16 * 1024 * 1024 {
        return -1;
    }
    let slice = unsafe { std::slice::from_raw_parts(jpeg, len) };
    let pkt = encode_binary_frame(1, width, height, slice);
    let Ok(guard) = global().session.lock() else { return -2 };
    let Some(ref sess) = *guard else { return -3 };
    let _ = sess.latest_frame_tx.send(Some(Arc::new(pkt)));
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_start_session(
    pairing_path: *const c_char,
    ddi_dir: *const c_char,
    runner_bundle_id: *const c_char,
    gateway_wss_url: *const c_char,
    jwt_token: *const c_char,
) -> i32 {
    let Some(wss_url) = cstr_to_opt_string(gateway_wss_url) else { return -1 };
    let Some(jwt_str) = cstr_to_opt_string(jwt_token) else { return -2 };
    let cfg = Arc::new(SessionConfig {
        pairing_path: cstr_to_opt_string(pairing_path),
        ddi_dir: cstr_to_opt_string(ddi_dir),
        runner_bundle_id: cstr_to_opt_string(runner_bundle_id).unwrap_or_default(),
        gateway_wss_url: wss_url,
    });

    let Ok(mut guard) = global().session.lock() else { return -3 };
    if guard.is_some() {
        return -4;
    }

    let (cancel_tx, cancel_rx) = watch::channel(false);
    let (latest_frame_tx, latest_frame_rx) = watch::channel::<Option<Arc<Vec<u8>>>>(None);
    let jwt = Arc::new(Mutex::new(jwt_str));
    let net_notify = Arc::new(Notify::new());
    let net_gen = Arc::new(AtomicU64::new(0));
    let (net_tx, net_rx) = watch::channel(0u64);
    let metrics = global().metrics.clone();

    let cancel_tx_bg = cancel_tx.clone();
    let frame_tx_bg = latest_frame_tx.clone();
    let jwt_bg = jwt.clone();
    let notify_bg = net_notify.clone();

    let thread = std::thread::spawn(move || {
        let rt = match tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .enable_all()
            .build()
        {
            Ok(r) => r,
            Err(e) => {
                metrics.set_state("error");
                metrics.set_error(format!("Tokio runtime init failed: {e}"));
                return;
            }
        };
        rt.block_on(run_session(
            cfg,
            metrics,
            jwt_bg,
            frame_tx_bg,
            latest_frame_rx,
            notify_bg,
            net_rx,
            cancel_tx_bg,
            cancel_rx,
        ));
    });

    *guard = Some(ActiveSession {
        cancel_tx,
        latest_frame_tx,
        jwt,
        net_notify,
        net_gen,
        net_tx,
        thread: Some(thread),
    });
    0
}

#[unsafe(no_mangle)]
pub extern "C" fn t3bridge_stop_session() -> i32 {
    let sess_opt = global().session.lock().ok().and_then(|mut g| g.take());
    if let Some(mut sess) = sess_opt {
        let _ = sess.cancel_tx.send(true);
        sess.net_notify.notify_waiters();
        if let Some(t) = sess.thread.take() {
            let _ = t.join();
        }
    }
    global().metrics.ws_connected.store(false, Ordering::Relaxed);
    global().metrics.wda_ready.store(false, Ordering::Relaxed);
    global().metrics.wda_authorized.store(false, Ordering::Relaxed);
    global().metrics.set_agent(AgentActivity::default());
    global().metrics.set_state("idle");
    0
}

#[cfg(test)]
mod tests {
    use super::*;

    fn spawn_socket(
        addr: SocketAddr,
        metrics: Arc<Metrics>,
        mut net_rx: watch::Receiver<u64>,
        cancel_tx: watch::Sender<bool>,
    ) -> tokio::task::JoinHandle<(bool, bool)> {
        let mut cancel_rx = cancel_tx.subscribe();
        tokio::spawn(async move {
            let (_logs, mut log_rx) = mpsc::channel(1);
            let (_frames, mut frame_rx) = watch::channel(None);
            let (_promos, mut promo_rx) = watch::channel(0);
            run_wss_once(
                &format!("ws://{addr}/ws/bridge"),
                "initial",
                metrics,
                &mut log_rx,
                &mut frame_rx,
                &mut promo_rx,
                &mut net_rx,
                &cancel_tx,
                &mut cancel_rx,
            )
            .await
        })
    }

    #[tokio::test]
    async fn agent_frames_update_one_consistent_snapshot() {
        let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
        let metrics = Arc::new(Metrics::new());
        let snapshot =
            || serde_json::from_str::<serde_json::Value>(&metrics.snapshot_json()).unwrap();
        assert_eq!(snapshot()["agent_state"], "idle");
        assert_eq!(snapshot()["agent_seq"], 0);
        let (_net, net_rx) = watch::channel(0);
        let (cancel, _) = watch::channel(false);
        let task = spawn_socket(
            listener.local_addr().unwrap(),
            metrics.clone(),
            net_rx,
            cancel.clone(),
        );
        let (socket, _) = listener.accept().await.unwrap();
        let mut ws = tokio_tungstenite::accept_async(socket).await.unwrap();
        let hello = ws.next().await.unwrap().unwrap();
        assert!(hello.to_text().unwrap().contains("hello"));

        for (index, activity) in [
            json!({"type":"agent_state","state":"acting","summary":"Selecting","action":"tap",
                "targetApp":"Calendar","ts":12345}),
            json!({"type":"agent_state","state":"done"}),
        ]
        .into_iter()
        .enumerate()
        {
            ws.send(Message::Text(activity.to_string().into()))
                .await
                .unwrap();
            // The pong is a barrier for processing the preceding activity frame.
            let ping = json!({"type":"ping","ts":1});
            ws.send(Message::Text(ping.to_string().into()))
                .await
                .unwrap();
            let pong = tokio::time::timeout(Duration::from_secs(2), ws.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            assert!(pong.to_text().unwrap().contains("pong"));
            let saved = snapshot();
            assert_eq!(saved["agent_seq"], index + 1);
            assert_eq!(saved["agent_state"], activity["state"]);
            assert_eq!(
                saved["agent_summary"],
                activity["summary"].as_str().unwrap_or_default()
            );
            assert_eq!(
                saved["agent_action"],
                activity["action"].as_str().unwrap_or_default()
            );
            assert_eq!(
                saved["agent_target_app"],
                activity["targetApp"].as_str().unwrap_or_default()
            );
            assert_eq!(
                saved["agent_updated_ms"],
                activity["ts"].as_u64().unwrap_or_default()
            );
        }
        cancel.send(true).unwrap();
        assert_eq!(task.await.unwrap(), (true, false));
        assert_eq!(snapshot()["agent_state"], "idle");
    }

    #[tokio::test]
    async fn unauthorized_waits_for_jwt_update_or_stop() {
        use tokio_tungstenite::tungstenite::handshake::server::{ErrorResponse, Request, Response};

        for stop in [false, true] {
            let listener = TcpListener::bind((Ipv4Addr::LOCALHOST, 0)).await.unwrap();
            let metrics = Arc::new(Metrics::new());
            let (net_tx, net_rx) = watch::channel(0);
            let (cancel_tx, _) = watch::channel(false);
            let jwt = Arc::new(Mutex::new("initial".to_owned()));
            let mut task = spawn_socket(
                listener.local_addr().unwrap(),
                metrics.clone(),
                net_rx,
                cancel_tx.clone(),
            );
            *global().session.lock().unwrap() = Some(ActiveSession {
                cancel_tx,
                latest_frame_tx: watch::channel(None).0,
                jwt: jwt.clone(),
                net_notify: Arc::new(Notify::new()),
                net_gen: Arc::new(AtomicU64::new(0)),
                net_tx,
                thread: None,
            });

            let (socket, _) = listener.accept().await.unwrap();
            let rejected =
                tokio_tungstenite::accept_hdr_async(socket, |_: &Request, _: Response| {
                    let mut error = ErrorResponse::new(None);
                    *error.status_mut() =
                        tokio_tungstenite::tungstenite::http::StatusCode::UNAUTHORIZED;
                    Err(error)
                })
                .await;
            assert!(rejected.is_err());
            assert!(
                tokio::time::timeout(Duration::from_millis(100), &mut task)
                    .await
                    .is_err()
            );
            let status: serde_json::Value = serde_json::from_str(&metrics.snapshot_json()).unwrap();
            assert_eq!(status["state"], "auth_expired");
            assert_eq!(status["last_error"], "HTTP 401: session expired");
            assert_eq!(status["gateway_connected"], false);
            if stop {
                global().metrics.set_agent(AgentActivity {
                    state: "acting".into(),
                    ..AgentActivity::default()
                });
                assert_eq!(t3bridge_stop_session(), 0);
                let saved: serde_json::Value =
                    serde_json::from_str(&global().metrics.snapshot_json()).unwrap();
                assert_eq!(saved["agent_state"], "idle");
            } else {
                let token = CString::new("replacement").unwrap();
                assert_eq!(t3bridge_update_jwt(token.as_ptr()), 0);
                assert_eq!(*jwt.lock().unwrap(), "replacement");
            }
            let outcome = tokio::time::timeout(Duration::from_secs(2), task)
                .await
                .unwrap()
                .unwrap();
            assert_eq!(outcome, (stop, !stop));
            if !stop {
                assert_eq!(t3bridge_stop_session(), 0);
            }
        }
    }

    #[test]
    fn parse_wda_status_health_distinguishes_unauthorized_inproc_from_ready() {
        let unauth = br#"{"value":{"ready":false,"inProcess":true,"authorized":false,"pid":4321,"authError":"XCTDaemonErrorDomain(41): Not authorized for performing UI testing actions."}}"#;
        let h = parse_wda_status_health(unauth);
        assert!(h.listening);
        assert!(h.in_process);
        assert!(!h.ready);
        assert!(!h.authorized);
        assert_eq!(h.pid, Some(4321));
        assert!(h.auth_error.contains("41"));

        // Older in-process build hardcoded ready=true without authorized -> must fail closed.
        let legacy_inproc = br#"{"value":{"ready":true,"inProcess":true}}"#;
        let h2 = parse_wda_status_health(legacy_inproc);
        assert!(h2.listening);
        assert!(h2.in_process);
        assert!(!h2.ready);
        assert!(!h2.authorized);

        // Authorized in-process build.
        let ok_inproc = br#"{"value":{"ready":true,"inProcess":true,"authorized":true,"pid":4321}}"#;
        let h3 = parse_wda_status_health(ok_inproc);
        assert!(h3.ready);
        assert!(h3.authorized);
        assert_eq!(h3.pid, Some(4321));

        // External WDA runner without inProcess/authorized keys.
        let ext = br#"{"value":{"ready":true,"state":"success"}}"#;
        let h4 = parse_wda_status_health(ext);
        assert!(h4.listening);
        assert!(!h4.in_process);
        assert!(h4.ready);
        assert!(h4.authorized);
    }

    #[test]
    fn binary_frame_header_matches_contract() {
        let pkt = encode_binary_frame(1, 1206, 2622, &[0xFF, 0xD8, 0xFF]);
        assert_eq!(pkt[0], b'T');
        assert_eq!(pkt[1], 1);
        assert_eq!(pkt[2], 1);
        assert_eq!(pkt[3], 0);
        assert_eq!(u32::from_le_bytes(pkt[4..8].try_into().unwrap()), 1206);
        assert_eq!(u32::from_le_bytes(pkt[8..12].try_into().unwrap()), 2622);
        assert_eq!(u32::from_le_bytes(pkt[12..16].try_into().unwrap()), 0);
        assert_eq!(&pkt[16..], &[0xFF, 0xD8, 0xFF]);
    }

    #[test]
    fn adaptive_profile_scales_down_on_poor_lte() {
        let fast = compute_adaptive_profile(true, 45, 10);
        assert_eq!((fast.target_fps, fast.max_dim), (15, 960));
        let med = compute_adaptive_profile(true, 220, 40);
        assert_eq!((med.target_fps, med.max_dim), (6, 720));
        let slow = compute_adaptive_profile(true, 500, 100);
        assert_eq!((slow.target_fps, slow.max_dim), (2, 560));
        let bad = compute_adaptive_profile(true, 1200, 700);
        assert_eq!((bad.target_fps, bad.max_dim), (1, 480));
        let offline = compute_adaptive_profile(false, 20, 5);
        assert_eq!(offline.target_fps, 1);
    }

    #[test]
    fn transport_ladder_orders_bridge_en0_utun_linklocal_loopback() {
        let ifaces = vec![
            IfaceInfo {
                name: "bridge100".into(),
                flags: vec!["UP".into(), "RUNNING".into()],
                is_running: true,
                is_loopback: false,
                is_p2p: false,
                ipv4: vec!["172.20.10.1".into()],
                ipv6: vec![],
            },
            IfaceInfo {
                name: "en0".into(),
                flags: vec!["UP".into(), "RUNNING".into()],
                is_running: true,
                is_loopback: false,
                is_p2p: false,
                ipv4: vec!["10.0.0.2".into()],
                ipv6: vec![],
            },
            IfaceInfo {
                name: "utun4".into(),
                flags: vec!["UP".into(), "RUNNING".into(), "P2P".into()],
                is_running: true,
                is_loopback: false,
                is_p2p: true,
                ipv4: vec!["100.64.0.5".into()],
                ipv6: vec![],
            },
            IfaceInfo {
                name: "llw0".into(),
                flags: vec!["UP".into(), "RUNNING".into()],
                is_running: true,
                is_loopback: false,
                is_p2p: false,
                ipv4: vec![],
                ipv6: vec!["fe80::1".into()],
            },
        ];
        let names: Vec<&str> = build_transport_ladder_from(&ifaces)
            .into_iter()
            .map(|c| c.transport_name())
            .collect();
        assert_eq!(
            names,
            vec![
                "loopback",
                "bridge100",
                "bridge100",
                "en0_wifi",
                "en0_wifi",
                "en0_wifi",
                "en0_wifi",
                "utun_ipv4",
                "utun_ipv4",
                "link_local_v6"
            ]
        );
    }

    #[test]
    fn http_response_parser_handles_chunked_and_content_length() {
        let cl = b"HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: 11\r\n\r\n{\"ok\":true}";
        let (st, hdrs, body) = parse_http_response(cl).unwrap();
        assert_eq!(st, 200);
        assert_eq!(hdrs[0], ("Content-Type".into(), "application/json".into()));
        assert_eq!(body, br#"{"ok":true}"#);

        let ch = b"HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n6\r\n{\"ok\":\r\n5\r\ntrue}\r\n0\r\n\r\n";
        let (st2, _, body2) = parse_http_response(ch).unwrap();
        assert_eq!(st2, 200);
        assert_eq!(body2, br#"{"ok":true}"#);
    }

    #[test]
    fn probe_all_interfaces_and_status_json_are_valid() {
        let all_p = t3bridge_probe_all_interfaces();
        let all_s = unsafe { CStr::from_ptr(all_p) }.to_str().unwrap().to_string();
        t3bridge_free_string(all_p);
        let av: serde_json::Value = serde_json::from_str(&all_s).unwrap();
        assert!(av["interfaces"].is_array());
        assert!(av["probes"].is_array());
        assert!(av.get("bridge100_49152").is_some());
        assert!(av.get("en0_49152").is_some());
        assert!(av.get("loopback_49152").is_some());
        let first_probe = av["probes"].as_array().unwrap().first().unwrap();
        assert_eq!(first_probe["iface"], "loopback_vpn");
        assert!(first_probe.get("tcp_ok").is_some());
        assert!(first_probe.get("rppairing_ok").is_some());

        let st = t3bridge_status_json();
        let ss = unsafe { CStr::from_ptr(st) }.to_str().unwrap().to_string();
        t3bridge_free_string(st);
        let sv: serde_json::Value = serde_json::from_str(&ss).unwrap();
        assert_eq!(sv["state"], "idle");
        assert!(sv.get("wda_authorized").is_some());
        assert!(sv.get("ewma_rtt_ms").is_some());
        assert!(sv.get("target_fps").is_some());
    }

    #[tokio::test]
    async fn local_ingest_overwrites_latest_frame_and_emits_backpressure_headers() {
        let (tx, mut rx) = watch::channel::<Option<Arc<Vec<u8>>>>(None);
        let metrics = Arc::new(Metrics::new());
        metrics.ws_connected.store(true, Ordering::Relaxed);
        metrics.ewma_rtt_ms.store(450, Ordering::Relaxed); // -> 2 fps / 560px / 0.42

        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let m_srv = metrics.clone();
        tokio::spawn(async move {
            let (s, _) = listener.accept().await.unwrap();
            let _ = handle_ingest_conn(s, tx, m_srv).await;
        });

        let mut client = TcpStream::connect(("127.0.0.1", port)).await.unwrap();
        let jpeg = [0xFFu8, 0xD8, 0x01, 0x02, 0xFF, 0xD9];
        let req = format!(
            "POST /frame HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: image/jpeg\r\nX-Frame-Width: 402\r\nX-Frame-Height: 874\r\nContent-Length: {}\r\n\r\n",
            jpeg.len()
        );
        client.write_all(req.as_bytes()).await.unwrap();
        client.write_all(&jpeg).await.unwrap();
        let mut resp = [0u8; 256];
        let n = client.read(&mut resp).await.unwrap();
        let resp_s = String::from_utf8_lossy(&resp[..n]);
        assert!(resp_s.contains("204 No Content"));
        assert!(resp_s.contains("X-Bridge-Connected: 1"));
        assert!(resp_s.contains("X-Bridge-Target-FPS: 2"));
        assert!(resp_s.contains("X-Bridge-Max-Dim: 560"));
        assert!(resp_s.contains("X-Bridge-Quality: 0.42"));

        rx.changed().await.unwrap();
        let frame = rx.borrow().clone().unwrap();
        assert_eq!(&frame[..4], &[b'T', 1, 1, 0]);
        assert_eq!(u32::from_le_bytes(frame[4..8].try_into().unwrap()), 402);
        assert_eq!(u32::from_le_bytes(frame[8..12].try_into().unwrap()), 874);
        assert_eq!(&frame[16..], &jpeg);
    }

    #[test]
    fn backoff_starts_at_zero_for_instant_handoff() {
        assert_eq!(backoff_with_jitter_ms(0), 0);
        assert!(backoff_with_jitter_ms(1) <= 120);
        assert!(backoff_with_jitter_ms(6) <= 6000);
    }

    #[test]
    fn try_decode_chunked_handles_partial_and_complete() {
        assert!(try_decode_chunked(b"6\r\n{\"ok\":").is_none());
        let full = b"6\r\n{\"ok\":\r\n5\r\ntrue}\r\n0\r\n\r\n";
        let (body, consumed) = try_decode_chunked(full).unwrap();
        assert_eq!(body, br#"{"ok":true}"#);
        assert_eq!(consumed, full.len());
    }

    #[tokio::test]
    async fn forward_local_http_reuses_keep_alive_connection() {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let port = listener.local_addr().unwrap().port();
        let accepted = Arc::new(AtomicU64::new(0));
        let accepted_c = accepted.clone();

        tokio::spawn(async move {
            let (mut s, _) = listener.accept().await.unwrap();
            accepted_c.fetch_add(1, Ordering::Relaxed);
            for i in 1..=2 {
                let mut buf = [0u8; 1024];
                let n = s.read(&mut buf).await.unwrap();
                if n == 0 {
                    break;
                }
                let body = format!("{{\"n\":{i}}}");
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: keep-alive\r\n\r\n{}",
                    body.len(),
                    body
                );
                s.write_all(resp.as_bytes()).await.unwrap();
            }
        });

        let (s1, _, b1) = forward_local_http(port, "GET", "/status", &[], &[]).await.unwrap();
        assert_eq!(s1, 200);
        assert_eq!(b1, br#"{"n":1}"#);
        let (s2, _, b2) = forward_local_http(port, "GET", "/status", &[], &[]).await.unwrap();
        assert_eq!(s2, 200);
        assert_eq!(b2, br#"{"n":2}"#);
        assert_eq!(accepted.load(Ordering::Relaxed), 1);
    }
}
