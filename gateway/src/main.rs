use std::path::PathBuf;
use std::sync::Arc;
use std::time::Duration;

use axum::serve::ListenerExt;
use t3_bridge_gateway::auth::AuthState;
use t3_bridge_gateway::state::{AppState, GatewayConfig};
use t3_bridge_gateway::{routes_ctl, routes_public, routes_wda};
use tokio::net::TcpListener;

struct CliArgs {
    subcommand: Option<String>,
    public_addr: String,
    wda_addr: String,
    ctl_addr: String,
    public_url: String,
    rp_id: Option<String>,
    data_dir: PathBuf,
    dev_pin: Option<String>,
    enroll_token: Option<String>,
    jwt_ttl_sec: u64,
    wda_timeout_sec: u64,
    wda_hold_sec: u64,
}

fn env_or(key: &str, default: &str) -> String {
    std::env::var(key).unwrap_or_else(|_| default.to_string())
}

fn parse_args() -> CliArgs {
    let mut raw: Vec<String> = std::env::args().skip(1).collect();
    let subcommand = match raw.first().map(String::as_str) {
        Some("install-service") | Some("uninstall-service") => Some(raw.remove(0)),
        _ => None,
    };

    let mut args = CliArgs {
        subcommand,
        public_addr: env_or("T3_BRIDGE_PUBLIC_ADDR", "127.0.0.1:8443"),
        wda_addr: env_or("T3_BRIDGE_WDA_ADDR", "127.0.0.1:8100"),
        ctl_addr: env_or("T3_BRIDGE_CTL_ADDR", "127.0.0.1:8101"),
        public_url: env_or("T3_BRIDGE_PUBLIC_URL", "http://127.0.0.1:8443"),
        rp_id: std::env::var("T3_BRIDGE_RP_ID").ok().filter(|s| !s.is_empty()),
        data_dir: PathBuf::from(env_or("T3_BRIDGE_DATA_DIR", "./data")),
        dev_pin: std::env::var("T3_BRIDGE_DEV_PIN").ok().filter(|s| !s.is_empty()),
        enroll_token: std::env::var("T3_BRIDGE_ENROLL_TOKEN")
            .ok()
            .filter(|s| !s.is_empty()),
        jwt_ttl_sec: env_or("T3_BRIDGE_JWT_TTL_SEC", "1800").parse().unwrap_or(1800),
        wda_timeout_sec: env_or("T3_BRIDGE_WDA_TIMEOUT_SEC", "30").parse().unwrap_or(30),
        wda_hold_sec: env_or("T3_BRIDGE_WDA_HOLD_SEC", "6").parse().unwrap_or(6),
    };

    let mut it = raw.into_iter();
    while let Some(flag) = it.next() {
        match flag.as_str() {
            "--public-addr" => {
                if let Some(v) = it.next() {
                    args.public_addr = v;
                }
            }
            "--wda-addr" => {
                if let Some(v) = it.next() {
                    args.wda_addr = v;
                }
            }
            "--ctl-addr" => {
                if let Some(v) = it.next() {
                    args.ctl_addr = v;
                }
            }
            "--public-url" => {
                if let Some(v) = it.next() {
                    args.public_url = v;
                }
            }
            "--rp-id" => {
                args.rp_id = it.next().filter(|s| !s.is_empty());
            }
            "--data-dir" => {
                if let Some(v) = it.next() {
                    args.data_dir = PathBuf::from(v);
                }
            }
            "--dev-pin" => {
                args.dev_pin = it.next().filter(|s| !s.is_empty());
            }
            "--enroll-token" => {
                args.enroll_token = it.next().filter(|s| !s.is_empty());
            }
            "--jwt-ttl-sec" => {
                if let Some(v) = it.next().and_then(|s| s.parse().ok()) {
                    args.jwt_ttl_sec = v;
                }
            }
            "--wda-timeout-sec" => {
                if let Some(v) = it.next().and_then(|s| s.parse().ok()) {
                    args.wda_timeout_sec = v;
                }
            }
            "--wda-hold-sec" => {
                if let Some(v) = it.next().and_then(|s| s.parse().ok()) {
                    args.wda_hold_sec = v;
                }
            }
            "--help" | "-h" => {
                eprintln!(
                    "t3-bridge-gateway [install-service | uninstall-service] [flags]\n\
                     \x20 --public-addr <addr>    Public Funnel listener (default 127.0.0.1:8443)\n\
                     \x20 --wda-addr <addr>       Localhost WDA proxy (default 127.0.0.1:8100)\n\
                     \x20 --ctl-addr <addr>       Localhost control/view/syslog (default 127.0.0.1:8101)\n\
                     \x20 --public-url <url>      External HTTPS origin (e.g. https://host.example)\n\
                     \x20 --rp-id <host>          Optional WebAuthn rpId override\n\
                     \x20 --data-dir <dir>        Persistent key/passkey dir (default ./data)\n\
                     \x20 --dev-pin <pin>         Optional dev PIN fallback (disabled if unset)\n\
                     \x20 --enroll-token <tok>    Optional token for enrolling extra passkeys\n\
                     \x20 --jwt-ttl-sec <sec>     JWT lifetime in seconds (default 1800)\n\
                     \x20 --wda-timeout-sec <sec> WDA proxy request timeout (default 30)\n\
                     \x20 --wda-hold-sec <sec>    Wait for bridge reconnect/handoff before failing (default 6)"
                );
                std::process::exit(0);
            }
            other => {
                eprintln!("unknown argument: {other}");
                std::process::exit(2);
            }
        }
    }
    args
}

fn derive_origin_and_rp(public_url: &str) -> (String, String, String) {
    let trimmed = public_url.trim_end_matches('/');
    let (scheme, rest) = if let Some(r) = trimmed.strip_prefix("https://") {
        ("https", r)
    } else if let Some(r) = trimmed.strip_prefix("http://") {
        ("http", r)
    } else {
        ("http", trimmed)
    };
    let host_port = rest.split('/').next().unwrap_or(rest);
    let host = if host_port.starts_with('[') {
        host_port
            .split(']')
            .next()
            .map(|h| format!("{h}]"))
            .unwrap_or_else(|| host_port.to_string())
    } else {
        host_port.split(':').next().unwrap_or(host_port).to_string()
    };
    let ws_scheme = if scheme == "https" { "wss" } else { "ws" };
    let origin = format!("{scheme}://{host_port}");
    let wss_url = format!("{ws_scheme}://{host_port}/ws/bridge");
    (origin, host, wss_url)
}

fn service_args_vec(args: &CliArgs) -> Vec<String> {
    let mut out = vec![
        "--public-addr".into(),
        args.public_addr.clone(),
        "--wda-addr".into(),
        args.wda_addr.clone(),
        "--ctl-addr".into(),
        args.ctl_addr.clone(),
        "--public-url".into(),
        args.public_url.clone(),
        "--data-dir".into(),
        args.data_dir.to_string_lossy().to_string(),
        "--jwt-ttl-sec".into(),
        args.jwt_ttl_sec.to_string(),
        "--wda-timeout-sec".into(),
        args.wda_timeout_sec.to_string(),
        "--wda-hold-sec".into(),
        args.wda_hold_sec.to_string(),
    ];
    if let Some(rp) = &args.rp_id {
        out.push("--rp-id".into());
        out.push(rp.clone());
    }
    if let Some(pin) = &args.dev_pin {
        out.push("--dev-pin".into());
        out.push(pin.clone());
    }
    if let Some(tok) = &args.enroll_token {
        out.push("--enroll-token".into());
        out.push(tok.clone());
    }
    out
}

#[cfg(target_os = "macos")]
fn install_service(args: &CliArgs) -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| format!("current_exe: {e}"))?;
    let home = std::env::var("HOME").map_err(|_| "HOME not set".to_string())?;
    let launch_dir = PathBuf::from(&home).join("Library/LaunchAgents");
    std::fs::create_dir_all(&launch_dir).map_err(|e| format!("mkdir LaunchAgents: {e}"))?;
    std::fs::create_dir_all(&args.data_dir).map_err(|e| format!("mkdir data_dir: {e}"))?;
    let plist_path = launch_dir.join("dev.t3bridge.gateway.plist");
    let log_path = args.data_dir.join("gateway.log");

    let mut prog_args = format!("    <string>{}</string>\n", xml_esc(&exe.to_string_lossy()));
    for a in service_args_vec(args) {
        prog_args.push_str(&format!("    <string>{}</string>\n", xml_esc(&a)));
    }
    let plist = format!(
        r#"<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key><string>dev.t3bridge.gateway</string>
  <key>ProgramArguments</key>
  <array>
{prog_args}  </array>
  <key>RunAtLoad</key><true/>
  <key>KeepAlive</key><true/>
  <key>StandardOutPath</key><string>{}</string>
  <key>StandardErrorPath</key><string>{}</string>
</dict>
</plist>
"#,
        xml_esc(&log_path.to_string_lossy()),
        xml_esc(&log_path.to_string_lossy())
    );
    std::fs::write(&plist_path, plist).map_err(|e| format!("write plist: {e}"))?;
    let uid_out = std::process::Command::new("id")
        .arg("-u")
        .output()
        .map_err(|e| format!("id -u: {e}"))?;
    let uid = String::from_utf8_lossy(&uid_out.stdout).trim().to_string();
    let domain = format!("gui/{uid}");
    let _ = std::process::Command::new("launchctl")
        .args(["bootout", &domain, &plist_path.to_string_lossy()])
        .status();
    let st = std::process::Command::new("launchctl")
        .args(["bootstrap", &domain, &plist_path.to_string_lossy()])
        .status()
        .map_err(|e| format!("launchctl bootstrap: {e}"))?;
    if !st.success() {
        return Err(format!("launchctl bootstrap failed ({st})"));
    }
    println!("Installed LaunchAgent: {}", plist_path.display());
    Ok(())
}

#[cfg(target_os = "macos")]
fn uninstall_service() -> Result<(), String> {
    let home = std::env::var("HOME").map_err(|_| "HOME not set".to_string())?;
    let plist_path = PathBuf::from(&home).join("Library/LaunchAgents/dev.t3bridge.gateway.plist");
    let uid_out = std::process::Command::new("id")
        .arg("-u")
        .output()
        .map_err(|e| format!("id -u: {e}"))?;
    let uid = String::from_utf8_lossy(&uid_out.stdout).trim().to_string();
    let _ = std::process::Command::new("launchctl")
        .args(["bootout", &format!("gui/{uid}"), &plist_path.to_string_lossy()])
        .status();
    if plist_path.exists() {
        std::fs::remove_file(&plist_path).map_err(|e| format!("remove plist: {e}"))?;
    }
    println!("Uninstalled LaunchAgent: dev.t3bridge.gateway");
    Ok(())
}

#[cfg(target_os = "macos")]
fn xml_esc(s: &str) -> String {
    s.replace('&', "&amp;")
        .replace('<', "&lt;")
        .replace('>', "&gt;")
}

#[cfg(windows)]
fn install_service(args: &CliArgs) -> Result<(), String> {
    let exe = std::env::current_exe().map_err(|e| format!("current_exe: {e}"))?;
    let local = std::env::var("LOCALAPPDATA").map_err(|_| "LOCALAPPDATA not set".to_string())?;
    let svc_dir = PathBuf::from(local).join("t3-bridge-gateway");
    std::fs::create_dir_all(&svc_dir).map_err(|e| format!("mkdir svc_dir: {e}"))?;
    let cmd_path = svc_dir.join("run.cmd");
    let log_path = svc_dir.join("gateway.log");
    let quoted_args = service_args_vec(args)
        .into_iter()
        .map(|a| {
            if a.contains(' ') {
                format!("\"{a}\"")
            } else {
                a
            }
        })
        .collect::<Vec<_>>()
        .join(" ");
    let script = format!(
        "@echo off\r\n\"{}\" {} >> \"{}\" 2>&1\r\n",
        exe.display(),
        quoted_args,
        log_path.display()
    );
    std::fs::write(&cmd_path, script).map_err(|e| format!("write run.cmd: {e}"))?;
    let tr = format!("cmd.exe /d /c \"{}\"", cmd_path.display());
    let st = std::process::Command::new("schtasks")
        .args([
            "/Create",
            "/TN",
            "T3BridgeGateway",
            "/SC",
            "ONLOGON",
            "/RL",
            "LIMITED",
            "/TR",
            &tr,
            "/F",
        ])
        .status()
        .map_err(|e| format!("schtasks create: {e}"))?;
    if !st.success() {
        return Err(format!("schtasks /Create failed ({st})"));
    }
    println!("Installed Scheduled Task T3BridgeGateway ({})", cmd_path.display());
    Ok(())
}

#[cfg(windows)]
fn uninstall_service() -> Result<(), String> {
    let _ = std::process::Command::new("schtasks")
        .args(["/Delete", "/TN", "T3BridgeGateway", "/F"])
        .status();
    println!("Uninstalled Scheduled Task T3BridgeGateway");
    Ok(())
}

#[cfg(not(any(target_os = "macos", windows)))]
fn install_service(_args: &CliArgs) -> Result<(), String> {
    Err("install-service is currently supported on macOS and Windows".into())
}

#[cfg(not(any(target_os = "macos", windows)))]
fn uninstall_service() -> Result<(), String> {
    Err("uninstall-service is currently supported on macOS and Windows".into())
}

#[tokio::main]
async fn main() {
    let args = parse_args();
    if let Some(sub) = args.subcommand.as_deref() {
        let res = match sub {
            "install-service" => install_service(&args),
            "uninstall-service" => uninstall_service(),
            _ => Ok(()),
        };
        if let Err(e) = res {
            eprintln!("error: {e}");
            std::process::exit(1);
        }
        return;
    }

    let (origin, derived_rp, gateway_wss_url) = derive_origin_and_rp(&args.public_url);
    let rp_id = args.rp_id.unwrap_or(derived_rp);
    let dev_pin_enabled = args.dev_pin.is_some();

    let auth = match AuthState::load(
        &args.data_dir,
        rp_id.clone(),
        origin.clone(),
        args.jwt_ttl_sec,
        args.dev_pin,
        args.enroll_token,
    ) {
        Ok(a) => Arc::new(a),
        Err(e) => {
            eprintln!("error initializing auth: {e}");
            std::process::exit(1);
        }
    };

    let config = GatewayConfig {
        public_addr: args.public_addr.clone(),
        wda_addr: args.wda_addr.clone(),
        ctl_addr: args.ctl_addr.clone(),
        public_url: args.public_url.clone(),
        gateway_wss_url: gateway_wss_url.clone(),
        rp_id: rp_id.clone(),
        origin: origin.clone(),
        wda_timeout: Duration::from_secs(args.wda_timeout_sec),
        wda_hold: Duration::from_secs(args.wda_hold_sec),
        jwt_ttl_sec: args.jwt_ttl_sec,
        dev_pin_enabled,
    };

    let state = AppState::new(config, auth);

    let pub_listener = TcpListener::bind(&args.public_addr)
        .await
        .unwrap_or_else(|e| panic!("bind public_addr {}: {e}", args.public_addr))
        .tap_io(|stream| {
            let _ = stream.set_nodelay(true);
        });
    let wda_listener = TcpListener::bind(&args.wda_addr)
        .await
        .unwrap_or_else(|e| panic!("bind wda_addr {}: {e}", args.wda_addr))
        .tap_io(|stream| {
            let _ = stream.set_nodelay(true);
        });
    let ctl_listener = TcpListener::bind(&args.ctl_addr)
        .await
        .unwrap_or_else(|e| panic!("bind ctl_addr {}: {e}", args.ctl_addr))
        .tap_io(|stream| {
            let _ = stream.set_nodelay(true);
        });

    println!(
        "t3-bridge-gateway listening: public={} wda={} ctl={} rpId={} origin={} wss={} devPin={}",
        args.public_addr, args.wda_addr, args.ctl_addr, rp_id, origin, gateway_wss_url, dev_pin_enabled
    );

    let pub_srv = axum::serve(pub_listener, routes_public::router(state.clone()));
    let wda_srv = axum::serve(wda_listener, routes_wda::router(state.clone()));
    let ctl_srv = axum::serve(ctl_listener, routes_ctl::router(state.clone()));

    tokio::select! {
        r = pub_srv => { if let Err(e) = r { eprintln!("public server error: {e}"); } }
        r = wda_srv => { if let Err(e) = r { eprintln!("wda proxy error: {e}"); } }
        r = ctl_srv => { if let Err(e) = r { eprintln!("ctl server error: {e}"); } }
        _ = tokio::signal::ctrl_c() => {
            println!("shutting down");
            let _ = state.stop_active_bridge().await;
        }
    }
}
