use idevice::remote_pairing::{RemotePairingClient, RpPairingFile};
use idevice::RemoteXpcClient;
use std::env;
use tokio::net::TcpStream;

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let args: Vec<String> = env::args().collect();
    let addr = args
        .get(1)
        .ok_or("Usage: t3-pair-wifi <[rsd_ipv6]:untrusted_tunnelservice_port> <out.mobiledevicepairing>")?;
    let out_path = args
        .get(2)
        .map(|s| s.as_str())
        .unwrap_or("/tmp/t3bridge_device.mobiledevicepairing");
    let host = "t3bridge";

    eprintln!("[1/5] Connecting to {addr}...");
    let stream = TcpStream::connect(addr).await?;
    let mut conn = RemoteXpcClient::new(stream).await?;
    conn.do_handshake().await?;
    let _root = conn.recv_root().await?;
    eprintln!("[2/5] RemoteXPC Handshake OK");

    let mut rpf = RpPairingFile::generate(host);
    let mut rpc = RemotePairingClient::new(conn, host);
    eprintln!("[3/5] attempt_pair_verify...");
    let _hs = rpc.attempt_pair_verify().await?;
    eprintln!("[4/5] validate_pairing (expected to fail -> triggers send_pair_verified_failed)...");
    let vr = rpc.validate_pairing(&mut rpf).await;
    eprintln!("[4/5] validate_pairing result: {vr:?}");

    eprintln!("[5/5] calling rpc.pair()...");
    rpc.pair(&mut rpf, async || {
        eprintln!(">>> PIN CALLBACK INVOKED -> returning 000000 <<<");
        "000000".to_string()
    })
    .await?;

    rpf.write_to_file(out_path).await?;
    println!("PAIRED! Saved RemotePairing file to {out_path}");
    Ok(())
}
