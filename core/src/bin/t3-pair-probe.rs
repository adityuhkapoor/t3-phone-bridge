use idevice::remote_pairing::tunnel::connect_tls_psk_tunnel_native;
use idevice::remote_pairing::{RemotePairingClient, RpPairingFile, RpPairingSocket};
use idevice::rsd::RsdHandshake;
use idevice::RsdService;
use idevice::services::dvt::xctest::XCUITestService;
use idevice::tcp::adapter::Adapter;
use idevice::provider::RsdProvider;
use std::env;
use std::net::IpAddr;
use std::time::Duration;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpStream;

async fn plist_send(stream: &mut TcpStream, xml: &str) -> Result<(), Box<dyn std::error::Error>> {
    let b = xml.as_bytes();
    stream.write_all(&(b.len() as u32).to_be_bytes()).await?;
    stream.write_all(b).await?;
    stream.flush().await?;
    Ok(())
}

async fn plist_recv(stream: &mut TcpStream) -> Result<String, Box<dyn std::error::Error>> {
    let mut len_b = [0u8; 4];
    stream.read_exact(&mut len_b).await?;
    let n = u32::from_be_bytes(len_b) as usize;
    let mut buf = vec![0u8; n];
    stream.read_exact(&mut buf).await?;
    Ok(String::from_utf8_lossy(&buf).into_owned())
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = env::args().collect();
    let mode = args.get(1).map(|s| s.as_str()).unwrap_or("");
    match mode {
        "rsd-lockdown" => {
            let addr = args.get(2).ok_or("usage: t3-pair-probe rsd-lockdown <[ipv6]:port> <out>")?;
            let out = args.get(3).ok_or("missing output path")?;
            eprintln!("[1/5] Connecting to remotepairingdeviced.lockdown.shim.remote at {addr}...");
            let mut stream = TcpStream::connect(addr).await?;
            let checkin = r#"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>Label</key><string>t3bridge</string><key>ProtocolVersion</key><string>2</string><key>Request</key><string>RSDCheckin</string></dict></plist>"#;
            plist_send(&mut stream, checkin).await?;
            let ack1 = plist_recv(&mut stream).await?;
            eprintln!("[2/5] ack1: {}", ack1.replace('\n', " "));
            let ack2 = plist_recv(&mut stream).await?;
            eprintln!("[2/5] ack2: {}", ack2.replace('\n', " "));
            if ack2.contains("<key>Error</key>") {
                return Err(format!("StartService error: {ack2}").into());
            }

            let host = "t3bridge";
            let mut rpf = RpPairingFile::generate(host);
            let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), host);
            eprintln!("[3/5] attempt_pair_verify...");
            let hs = tokio::time::timeout(Duration::from_secs(10), rpc.attempt_pair_verify()).await??;
            eprintln!("[3/5] handshake: {hs:#?}");
            eprintln!("[4/5] validate_pairing...");
            let vr = tokio::time::timeout(Duration::from_secs(10), rpc.validate_pairing(&mut rpf)).await?;
            eprintln!("[4/5] validate_pairing result: {vr:?}");
            eprintln!("[5/5] rpc.pair()...");
            tokio::time::timeout(
                Duration::from_secs(30),
                rpc.pair(&mut rpf, async || {
                    eprintln!(">>> PIN callback fired -> 000000 <<<");
                    "000000".to_string()
                }),
            )
            .await??;
            rpf.write_to_file(out).await?;
            println!("SUCCESS! Promptless Wi-Fi RSD pairing saved to {out}");
        }
        "direct-raw" => {
            let addr = args.get(2).ok_or("usage: t3-pair-probe direct-raw <ip:49152>")?;
            eprintln!("[1] Connecting raw TCP to {addr}...");
            let mut stream = TcpStream::connect(addr).await?;
            let payload = serde_json::json!({
                "message": {
                    "plain": {
                        "_0": {
                            "request": {
                                "_0": {
                                    "handshake": {
                                        "_0": {
                                            "hostOptions": { "attemptPairVerify": true },
                                            "wireProtocolVersion": 24
                                        }
                                    }
                                }
                            }
                        }
                    }
                },
                "originatedBy": "host",
                "sequenceNumber": 0
            })
            .to_string();
            let b = payload.as_bytes();
            let mut frame = Vec::with_capacity(9 + 2 + b.len());
            frame.extend_from_slice(b"RPPairing");
            frame.extend_from_slice(&(b.len() as u16).to_be_bytes());
            frame.extend_from_slice(b);
            eprintln!("[2] Sending {} bytes (magic=RPPairing, len={})...", frame.len(), b.len());
            stream.write_all(&frame).await?;
            stream.flush().await?;
            let mut resp = vec![0u8; 4096];
            match tokio::time::timeout(Duration::from_secs(5), stream.read(&mut resp)).await {
                Ok(Ok(0)) => println!("EOF (0 bytes returned)"),
                Ok(Ok(n)) => {
                    println!("READ {n} bytes:");
                    println!("UTF8: {}", String::from_utf8_lossy(&resp[..n]));
                    println!("HEX:  {:02x?}", &resp[..n.min(64)]);
                }
                Ok(Err(e)) => println!("READ ERR: {e}"),
                Err(_) => println!("READ TIMEOUT (5s)"),
            }
        }
        "verify" => {
            let addr = args.get(2).ok_or("usage: t3-pair-probe verify <ip:49152> <pairing>")?;
            let path = args.get(3).ok_or("missing pairing path")?;
            let ip_s = addr.rsplit_once(':').map(|(h, _)| h).ok_or("bad addr")?;
            let mut rpf = RpPairingFile::read_from_file(path).await?;
            let stream = TcpStream::connect(addr).await?;
            let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), "t3bridge");
            rpc.attempt_pair_verify().await?;
            rpc.validate_pairing(&mut rpf).await?;
            eprintln!("validate_pairing OK!");
            let tun_port = rpc.create_tcp_listener().await?;
            eprintln!("create_tcp_listener OK -> port {tun_port}");
            let tun_stream = TcpStream::connect(format!("{ip_s}:{tun_port}")).await?;
            let cdt = connect_tls_psk_tunnel_native(tun_stream, rpc.encryption_key()).await?;
            let our_ip: IpAddr = cdt.info.client_address.parse()?;
            let their_ip: IpAddr = cdt.info.server_address.parse()?;
            let rsd_port = cdt.info.server_rsd_port;
            let mtu = cdt.info.mtu as usize;
            let mut adapter = Adapter::new(Box::new(cdt.into_inner()), our_ip, their_ip);
            adapter.set_mss(mtu.min(8192) - 60);
            let mut handle = adapter.to_async_handle();
            let rsd_stream = handle.connect_to_service_port(rsd_port).await?;
            let hs = RsdHandshake::new(rsd_stream).await?;
            println!("VERIFIED! RsdHandshake OK — {} services advertised", hs.services.len());
        }
        "lockdown-probe" => {
            let addr = args.get(2).ok_or("usage: t3-pair-probe lockdown-probe <ip:62078>")?;
            let mut s = tokio::time::timeout(Duration::from_secs(5), TcpStream::connect(addr)).await??;
            let qt = r#"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>Label</key><string>t3bridge</string><key>Request</key><string>QueryType</string></dict></plist>"#;
            plist_send(&mut s, qt).await?;
            println!("QueryType: {}", tokio::time::timeout(Duration::from_secs(5), plist_recv(&mut s)).await??.replace('\n', " "));
            let gv = r#"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>Label</key><string>t3bridge</string><key>Request</key><string>GetValue</string><key>Key</key><string>ProductVersion</string></dict></plist>"#;
            plist_send(&mut s, gv).await?;
            println!("GetValue(ProductVersion): {}", tokio::time::timeout(Duration::from_secs(5), plist_recv(&mut s)).await??.replace('\n', " "));
            let ss = r#"<?xml version="1.0" encoding="UTF-8"?><!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd"><plist version="1.0"><dict><key>Label</key><string>t3bridge</string><key>Request</key><string>StartService</string><key>Service</key><string>com.apple.internal.devicecompute.CoreDeviceProxy</string></dict></plist>"#;
            plist_send(&mut s, ss).await?;
            println!("StartService(CoreDeviceProxy unauth): {}", tokio::time::timeout(Duration::from_secs(5), plist_recv(&mut s)).await??.replace('\n', " "));
        }
        "rsd-lockdown-ss" => {
            let addr = args.get(2).ok_or("usage: t3-pair-probe rsd-lockdown-ss <ip:49152> <pairing> <service>")?;
            let path = args.get(3).ok_or("missing pairing path")?;
            let svc = args.get(4).ok_or("missing service name")?;
            let ip_s = addr.rsplit_once(':').map(|(h, _)| h).ok_or("bad addr")?;
            let mut rpf = RpPairingFile::read_from_file(path).await?;
            let stream = TcpStream::connect(addr).await?;
            let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), "t3bridge");
            rpc.attempt_pair_verify().await?;
            rpc.validate_pairing(&mut rpf).await?;
            let tun_port = rpc.create_tcp_listener().await?;
            let tun_stream = TcpStream::connect(format!("{ip_s}:{tun_port}")).await?;
            let cdt = connect_tls_psk_tunnel_native(tun_stream, rpc.encryption_key()).await?;
            let our_ip: IpAddr = cdt.info.client_address.parse()?;
            let their_ip: IpAddr = cdt.info.server_address.parse()?;
            let rsd_port = cdt.info.server_rsd_port;
            let mtu = cdt.info.mtu as usize;
            let mut adapter = Adapter::new(Box::new(cdt.into_inner()), our_ip, their_ip);
            adapter.set_mss(mtu.min(8192) - 60);
            let mut handle = adapter.to_async_handle();
            let rsd_stream = handle.connect_to_service_port(rsd_port).await?;
            let mut hs = RsdHandshake::new(rsd_stream).await?;
            let mut ld = idevice::services::lockdown::LockdownClient::connect_rsd(&mut handle, &mut hs).await?;
            let res = ld.start_service(svc.clone()).await;
            println!("StartService({svc}) REPLY: {res:?}");
        }
        "auth-pid" => {
            let addr = args.get(2).ok_or("usage: t3-pair-probe auth-pid <ip:49152> <pairing> <pid> <hold_secs>")?;
            let path = args.get(3).ok_or("missing pairing path")?;
            let pid: u64 = args.get(4).ok_or("missing pid")?.parse()?;
            let hold_secs: u64 = args.get(5).map(|s| s.parse()).transpose()?.unwrap_or(20);
            let ip_s = addr.rsplit_once(':').map(|(h, _)| h).ok_or("bad addr")?;
            let mut rpf = RpPairingFile::read_from_file(path).await?;
            let stream = TcpStream::connect(addr).await?;
            let mut rpc = RemotePairingClient::new(RpPairingSocket::new(stream), "t3bridge");
            rpc.attempt_pair_verify().await?;
            rpc.validate_pairing(&mut rpf).await?;
            let tun_port = rpc.create_tcp_listener().await?;
            let tun_stream = TcpStream::connect(format!("{ip_s}:{tun_port}")).await?;
            let cdt = connect_tls_psk_tunnel_native(tun_stream, rpc.encryption_key()).await?;
            let our_ip: IpAddr = cdt.info.client_address.parse()?;
            let their_ip: IpAddr = cdt.info.server_address.parse()?;
            let rsd_port = cdt.info.server_rsd_port;
            let mtu = cdt.info.mtu as usize;
            let mut adapter = Adapter::new(Box::new(cdt.into_inner()), our_ip, their_ip);
            adapter.set_mss(mtu.min(8192) - 60);
            let mut handle = adapter.to_async_handle();
            let rsd_stream = handle.connect_to_service_port(rsd_port).await?;
            let hs = RsdHandshake::new(rsd_stream).await?;
            eprintln!("RSD OK ({} services); authorizing PID {pid}...", hs.services.len());
            let guard = XCUITestService::authorize_pid_rsd(&mut handle, &hs, 18, pid).await?;
            println!("AUTHORIZED PID {pid}! Holding ctrl channel for {hold_secs}s...");
            tokio::time::sleep(Duration::from_secs(hold_secs)).await;
            drop(guard);
            println!("DROPPED ctrl channel for PID {pid}!");
        }
        _ => {
            return Err("usage: t3-pair-probe <rsd-lockdown|direct-raw|verify|auth-pid> ...".into());
        }
    }
    Ok(())
}
