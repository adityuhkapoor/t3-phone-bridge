use std::collections::HashMap;
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::time::{Duration, Instant};

use base64::engine::general_purpose::{URL_SAFE_NO_PAD};
use base64::Engine as _;
use ciborium::value::Value as CborValue;
use hmac::{Hmac, Mac};
use p256::ecdsa::signature::Verifier;
use p256::ecdsa::{Signature, VerifyingKey};
use p256::EncodedPoint;
use rand::RngCore;
use serde::{Deserialize, Serialize};
use sha2::{Digest, Sha256};
use subtle::ConstantTimeEq;
use tokio::sync::Mutex;

use crate::state::unix_secs;

type HmacSha256 = Hmac<Sha256>;

pub const REFRESH_TTL_SEC: u64 = 7 * 86_400;
const CHALLENGE_TTL: Duration = Duration::from_secs(300);

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct StoredPasskey {
    pub id: String,
    pub label: String,
    pub pub_x_b64u: String,
    pub pub_y_b64u: String,
    pub sign_count: u32,
    pub created_at: u64,
}

#[derive(Debug, Clone, Serialize, Deserialize)]
pub struct JwtClaims {
    pub sub: String,
    pub iat: u64,
    pub exp: u64,
    pub jti: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub typ: Option<String>,
}

struct PendingChallenge {
    kind: ChallengeKind,
    redirect: String,
    label: String,
    created_at: Instant,
}

#[derive(Clone, Copy, PartialEq, Eq)]
pub enum ChallengeKind {
    Register,
    Login,
}

pub struct AuthState {
    secret: Vec<u8>,
    jwt_ttl_sec: u64,
    passkeys_path: PathBuf,
    rp_id: String,
    origin: String,
    dev_pin: Option<String>,
    enroll_token: Option<String>,
    passkeys: Mutex<Vec<StoredPasskey>>,
    challenges: Mutex<HashMap<String, PendingChallenge>>,
}

impl AuthState {
    pub fn load(
        data_dir: &Path,
        rp_id: String,
        origin: String,
        jwt_ttl_sec: u64,
        dev_pin: Option<String>,
        enroll_token: Option<String>,
    ) -> Result<Self, String> {
        std::fs::create_dir_all(data_dir).map_err(|e| format!("create data dir: {e}"))?;
        let secret_path = data_dir.join("jwt_secret.key");
        let secret = if secret_path.exists() {
            let raw = std::fs::read_to_string(&secret_path)
                .map_err(|e| format!("read jwt_secret.key: {e}"))?;
            URL_SAFE_NO_PAD
                .decode(raw.trim())
                .map_err(|e| format!("decode jwt_secret.key: {e}"))?
        } else {
            let mut buf = vec![0u8; 32];
            rand::thread_rng().fill_bytes(&mut buf);
            let encoded = URL_SAFE_NO_PAD.encode(&buf);
            std::fs::write(&secret_path, encoded)
                .map_err(|e| format!("write jwt_secret.key: {e}"))?;
            buf
        };
        if secret.len() < 16 {
            return Err("jwt_secret.key must be at least 16 bytes".into());
        }

        let passkeys_path = data_dir.join("passkeys.json");
        let passkeys = if passkeys_path.exists() {
            let raw = std::fs::read_to_string(&passkeys_path)
                .map_err(|e| format!("read passkeys.json: {e}"))?;
            serde_json::from_str(&raw).map_err(|e| format!("parse passkeys.json: {e}"))?
        } else {
            Vec::new()
        };

        Ok(Self {
            secret,
            jwt_ttl_sec,
            passkeys_path,
            rp_id,
            origin,
            dev_pin,
            enroll_token,
            passkeys: Mutex::new(passkeys),
            challenges: Mutex::new(HashMap::new()),
        })
    }

    pub fn rp_id(&self) -> &str {
        &self.rp_id
    }

    pub fn origin(&self) -> &str {
        &self.origin
    }

    pub fn dev_pin_enabled(&self) -> bool {
        self.dev_pin.is_some()
    }

    pub async fn passkey_count(&self) -> usize {
        self.passkeys.lock().await.len()
    }

    pub async fn allow_registration(&self, enroll_token: Option<&str>) -> bool {
        let count = self.passkeys.lock().await.len();
        if count == 0 {
            return true;
        }
        if let (Some(expected), Some(got)) = (self.enroll_token.as_deref(), enroll_token) {
            return ct_eq_str(expected, got);
        }
        if let (Some(pin), Some(got)) = (self.dev_pin.as_deref(), enroll_token) {
            return ct_eq_str(pin, got);
        }
        false
    }

    pub fn verify_dev_pin(&self, pin: &str) -> bool {
        match self.dev_pin.as_deref() {
            Some(expected) => !expected.is_empty() && ct_eq_str(expected, pin),
            None => false,
        }
    }

    pub async fn issue_challenge(&self, kind: ChallengeKind, redirect: String, label: String) -> String {
        let mut raw = [0u8; 32];
        rand::thread_rng().fill_bytes(&mut raw);
        let challenge = URL_SAFE_NO_PAD.encode(raw);
        let mut map = self.challenges.lock().await;
        map.retain(|_, v| v.created_at.elapsed() < CHALLENGE_TTL);
        map.insert(
            challenge.clone(),
            PendingChallenge {
                kind,
                redirect,
                label,
                created_at: Instant::now(),
            },
        );
        challenge
    }

    pub async fn take_challenge(&self, challenge: &str, expected: ChallengeKind) -> Option<(String, String)> {
        let mut map = self.challenges.lock().await;
        let entry = map.remove(challenge)?;
        if entry.kind != expected || entry.created_at.elapsed() >= CHALLENGE_TTL {
            return None;
        }
        Some((entry.redirect, entry.label))
    }

    pub async fn list_credential_ids(&self) -> Vec<String> {
        self.passkeys.lock().await.iter().map(|p| p.id.clone()).collect()
    }

    pub async fn finish_registration(
        &self,
        client_data_json_b64u: &str,
        attestation_object_b64u: &str,
        expected_id_b64u: &str,
        override_label: Option<String>,
    ) -> Result<(String, String), String> {
        let (sub, redirect) = self
            .authenticate_registration(
                client_data_json_b64u,
                attestation_object_b64u,
                expected_id_b64u,
                override_label,
            )
            .await?;
        Ok((self.mint_jwt(&sub)?, redirect))
    }

    pub(crate) async fn authenticate_registration(
        &self,
        client_data_json_b64u: &str,
        attestation_object_b64u: &str,
        expected_id_b64u: &str,
        override_label: Option<String>,
    ) -> Result<(String, String), String> {
        let client_bytes = URL_SAFE_NO_PAD
            .decode(client_data_json_b64u)
            .map_err(|_| "invalid clientDataJSON base64url")?;
        let client: ClientData =
            serde_json::from_slice(&client_bytes).map_err(|_| "invalid clientDataJSON")?;
        if client.kind != "webauthn.create" {
            return Err("unexpected clientData type".into());
        }
        if client.origin != self.origin {
            return Err(format!("origin mismatch: expected {}", self.origin));
        }
        let (redirect, stored_label) = self
            .take_challenge(&client.challenge, ChallengeKind::Register)
            .await
            .ok_or_else(|| "invalid or expired registration challenge".to_string())?;

        let att_bytes = URL_SAFE_NO_PAD
            .decode(attestation_object_b64u)
            .map_err(|_| "invalid attestationObject base64url")?;
        let att_val: CborValue = ciborium::de::from_reader(Cursor::new(&att_bytes))
            .map_err(|_| "invalid attestationObject CBOR")?;
        let auth_data = cbor_map_bytes(&att_val, "authData")
            .ok_or_else(|| "missing authData in attestationObject".to_string())?;

        let parsed = parse_auth_data(auth_data, true)?;
        verify_rp_id_hash(&parsed.rp_id_hash, &self.rp_id)?;
        if parsed.flags & 0x01 == 0 {
            return Err("user presence flag not set".into());
        }
        if parsed.flags & 0x04 == 0 {
            return Err("user verification (Face ID/PIN) flag not set".into());
        }

        let (cred_id, pub_x, pub_y) = parsed
            .attested_credential
            .ok_or_else(|| "missing attested credential data".to_string())?;
        let cred_id_b64u = URL_SAFE_NO_PAD.encode(&cred_id);
        if !expected_id_b64u.is_empty() && expected_id_b64u != cred_id_b64u {
            return Err("credential ID mismatch".into());
        }

        // Validate the public key point immediately so invalid keys are never stored.
        let _ = build_verifying_key(&pub_x, &pub_y)?;

        let label = override_label
            .filter(|s| !s.trim().is_empty())
            .unwrap_or_else(|| {
                if stored_label.trim().is_empty() {
                    "Passkey".into()
                } else {
                    stored_label
                }
            });

        let pk = StoredPasskey {
            id: cred_id_b64u,
            label,
            pub_x_b64u: URL_SAFE_NO_PAD.encode(&pub_x),
            pub_y_b64u: URL_SAFE_NO_PAD.encode(&pub_y),
            sign_count: parsed.sign_count,
            created_at: unix_secs(),
        };

        let mut list = self.passkeys.lock().await;
        list.retain(|p| p.id != pk.id);
        list.push(pk.clone());
        let json = serde_json::to_string_pretty(&*list)
            .map_err(|e| format!("serialize passkeys: {e}"))?;
        std::fs::write(&self.passkeys_path, json)
            .map_err(|e| format!("write passkeys.json: {e}"))?;

        Ok((pk.id, redirect))
    }

    pub async fn finish_login(
        &self,
        credential_id_b64u: &str,
        client_data_json_b64u: &str,
        auth_data_b64u: &str,
        signature_b64u: &str,
    ) -> Result<(String, String), String> {
        let (sub, redirect) = self
            .authenticate_login(
                credential_id_b64u,
                client_data_json_b64u,
                auth_data_b64u,
                signature_b64u,
            )
            .await?;
        Ok((self.mint_jwt(&sub)?, redirect))
    }

    pub(crate) async fn authenticate_login(
        &self,
        credential_id_b64u: &str,
        client_data_json_b64u: &str,
        auth_data_b64u: &str,
        signature_b64u: &str,
    ) -> Result<(String, String), String> {
        let client_bytes = URL_SAFE_NO_PAD
            .decode(client_data_json_b64u)
            .map_err(|_| "invalid clientDataJSON base64url")?;
        let client: ClientData =
            serde_json::from_slice(&client_bytes).map_err(|_| "invalid clientDataJSON")?;
        if client.kind != "webauthn.get" {
            return Err("unexpected clientData type".into());
        }
        if client.origin != self.origin {
            return Err(format!("origin mismatch: expected {}", self.origin));
        }
        let (redirect, _) = self
            .take_challenge(&client.challenge, ChallengeKind::Login)
            .await
            .ok_or_else(|| "invalid or expired login challenge".to_string())?;

        let auth_data = URL_SAFE_NO_PAD
            .decode(auth_data_b64u)
            .map_err(|_| "invalid authenticatorData base64url")?;
        let sig_bytes = URL_SAFE_NO_PAD
            .decode(signature_b64u)
            .map_err(|_| "invalid signature base64url")?;

        let parsed = parse_auth_data(&auth_data, false)?;
        verify_rp_id_hash(&parsed.rp_id_hash, &self.rp_id)?;
        if parsed.flags & 0x01 == 0 {
            return Err("user presence flag not set".into());
        }
        if parsed.flags & 0x04 == 0 {
            return Err("user verification (Face ID/PIN) flag not set".into());
        }

        let mut list = self.passkeys.lock().await;
        let pk = list
            .iter_mut()
            .find(|p| p.id == credential_id_b64u)
            .ok_or_else(|| "unknown passkey credential".to_string())?;

        let x = URL_SAFE_NO_PAD
            .decode(&pk.pub_x_b64u)
            .map_err(|_| "corrupt stored key x")?;
        let y = URL_SAFE_NO_PAD
            .decode(&pk.pub_y_b64u)
            .map_err(|_| "corrupt stored key y")?;
        let vk = build_verifying_key(&x, &y)?;
        let sig = Signature::from_der(&sig_bytes).map_err(|_| "invalid DER ES256 signature")?;

        let client_hash = Sha256::digest(&client_bytes);
        let mut signed_msg = Vec::with_capacity(auth_data.len() + client_hash.len());
        signed_msg.extend_from_slice(&auth_data);
        signed_msg.extend_from_slice(&client_hash);

        vk.verify(&signed_msg, &sig)
            .map_err(|_| "passkey signature verification failed".to_string())?;

        let pk_id = pk.id.clone();
        if (parsed.sign_count > 0 || pk.sign_count > 0) && parsed.sign_count <= pk.sign_count {
            return Err("authenticator signCount regression detected".into());
        }
        if parsed.sign_count > pk.sign_count {
            pk.sign_count = parsed.sign_count;
            let json = serde_json::to_string_pretty(&*list)
                .map_err(|e| format!("serialize passkeys: {e}"))?;
            std::fs::write(&self.passkeys_path, json)
                .map_err(|e| format!("write passkeys.json: {e}"))?;
        }

        Ok((pk_id, redirect))
    }

    pub fn mint_jwt(&self, sub: &str) -> Result<String, String> {
        self.issue_token(sub, Some("access"), self.jwt_ttl_sec)
    }

    pub fn issue_refresh_token(&self, sub: &str) -> Result<String, String> {
        self.issue_token(sub, Some("refresh"), REFRESH_TTL_SEC)
    }

    fn issue_token(&self, sub: &str, typ: Option<&str>, ttl: u64) -> Result<String, String> {
        let now = unix_secs();
        let mut jti_raw = [0u8; 12];
        rand::thread_rng().fill_bytes(&mut jti_raw);
        let claims = JwtClaims {
            sub: sub.to_string(),
            iat: now,
            exp: now + ttl,
            typ: typ.map(str::to_owned),
            jti: URL_SAFE_NO_PAD.encode(jti_raw),
        };
        let header_b64 = URL_SAFE_NO_PAD.encode(br#"{"alg":"HS256","typ":"JWT"}"#);
        let payload_json =
            serde_json::to_vec(&claims).map_err(|e| format!("encode jwt claims: {e}"))?;
        let payload_b64 = URL_SAFE_NO_PAD.encode(payload_json);
        let signing_input = format!("{header_b64}.{payload_b64}");

        let mut mac =
            HmacSha256::new_from_slice(&self.secret).map_err(|e| format!("hmac init: {e}"))?;
        mac.update(signing_input.as_bytes());
        let sig_b64 = URL_SAFE_NO_PAD.encode(mac.finalize().into_bytes());
        Ok(format!("{signing_input}.{sig_b64}"))
    }

    pub fn verify_jwt(&self, token: &str) -> Result<JwtClaims, &'static str> {
        let claims = self.verify_refresh_or_access(token)?;
        if claims.typ.as_deref() == Some("refresh") {
            return Err("access token required");
        }
        Ok(claims)
    }

    pub fn verify_refresh_or_access(&self, token: &str) -> Result<JwtClaims, &'static str> {
        let mut parts = token.split('.');
        let header_b64 = parts.next().ok_or("malformed jwt")?;
        let payload_b64 = parts.next().ok_or("malformed jwt")?;
        let sig_b64 = parts.next().ok_or("malformed jwt")?;
        if parts.next().is_some() {
            return Err("malformed jwt");
        }

        let signing_input = format!("{header_b64}.{payload_b64}");
        let mut mac = HmacSha256::new_from_slice(&self.secret).map_err(|_| "hmac error")?;
        mac.update(signing_input.as_bytes());
        let expected_sig = mac.finalize().into_bytes();
        let got_sig = URL_SAFE_NO_PAD
            .decode(sig_b64)
            .map_err(|_| "invalid jwt signature encoding")?;
        if got_sig.len() != expected_sig.len() || got_sig.ct_eq(&expected_sig).unwrap_u8() != 1 {
            return Err("invalid jwt signature");
        }

        let header_bytes = URL_SAFE_NO_PAD
            .decode(header_b64)
            .map_err(|_| "invalid jwt header")?;
        let header: serde_json::Value =
            serde_json::from_slice(&header_bytes).map_err(|_| "invalid jwt header json")?;
        if header.get("alg").and_then(|v| v.as_str()) != Some("HS256") {
            return Err("unsupported jwt alg");
        }

        let payload_bytes = URL_SAFE_NO_PAD
            .decode(payload_b64)
            .map_err(|_| "invalid jwt payload")?;
        let claims: JwtClaims =
            serde_json::from_slice(&payload_bytes).map_err(|_| "invalid jwt claims")?;
        // Tokens issued before typed JWTs are legacy access tokens.
        if !matches!(claims.typ.as_deref(), None | Some("access" | "refresh")) {
            return Err("invalid jwt type");
        }
        if claims.exp <= unix_secs() {
            return Err("jwt expired");
        }
        Ok(claims)
    }
}

pub fn sanitize_redirect(raw: Option<&str>) -> String {
    let default = "t3bridge://auth";
    let Some(r) = raw.map(str::trim).filter(|s| !s.is_empty()) else {
        return default.to_string();
    };
    if r.starts_with("t3bridge://") {
        return r.to_string();
    }
    default.to_string()
}

pub fn build_redirect_url(base: &str, jwt: &str, gateway_wss_url: &str) -> String {
    let sep = if base.contains('?') { '&' } else { '?' };
    format!(
        "{base}{sep}jwt={}&gateway={}",
        percent_encode_query(jwt),
        percent_encode_query(gateway_wss_url)
    )
}

pub fn percent_encode_query(s: &str) -> String {
    let mut out = String::with_capacity(s.len() + 8);
    for b in s.bytes() {
        match b {
            b'A'..=b'Z' | b'a'..=b'z' | b'0'..=b'9' | b'-' | b'_' | b'.' | b'~' => {
                out.push(b as char);
            }
            _ => out.push_str(&format!("%{b:02X}")),
        }
    }
    out
}

fn ct_eq_str(a: &str, b: &str) -> bool {
    let ab = a.as_bytes();
    let bb = b.as_bytes();
    ab.len() == bb.len() && ab.ct_eq(bb).unwrap_u8() == 1
}

#[derive(Deserialize)]
struct ClientData {
    #[serde(rename = "type")]
    kind: String,
    challenge: String,
    origin: String,
}

struct ParsedAuthData {
    rp_id_hash: [u8; 32],
    flags: u8,
    sign_count: u32,
    attested_credential: Option<(Vec<u8>, Vec<u8>, Vec<u8>)>,
}

fn parse_auth_data(data: &[u8], expect_attested: bool) -> Result<ParsedAuthData, String> {
    if data.len() < 37 {
        return Err("authenticatorData too short".into());
    }
    let mut rp_id_hash = [0u8; 32];
    rp_id_hash.copy_from_slice(&data[0..32]);
    let flags = data[32];
    let sign_count = u32::from_be_bytes(data[33..37].try_into().unwrap());

    let attested_credential = if expect_attested {
        if flags & 0x40 == 0 {
            return Err("AT flag missing in registration authData".into());
        }
        if data.len() < 55 {
            return Err("attested credential data too short".into());
        }
        let cred_len = u16::from_be_bytes(data[53..55].try_into().unwrap()) as usize;
        let cred_end = 55 + cred_len;
        if data.len() < cred_end {
            return Err("credential ID truncated".into());
        }
        let cred_id = data[55..cred_end].to_vec();
        let cose_val: CborValue = ciborium::de::from_reader(Cursor::new(&data[cred_end..]))
            .map_err(|_| "invalid COSE public key CBOR".to_string())?;
        let (x, y) = parse_cose_es256_key(&cose_val)?;
        Some((cred_id, x, y))
    } else {
        None
    };

    Ok(ParsedAuthData {
        rp_id_hash,
        flags,
        sign_count,
        attested_credential,
    })
}

fn verify_rp_id_hash(got: &[u8; 32], rp_id: &str) -> Result<(), String> {
    let expected = Sha256::digest(rp_id.as_bytes());
    if got.ct_eq(&expected[..]).unwrap_u8() != 1 {
        return Err("rpIdHash mismatch".into());
    }
    Ok(())
}

fn cbor_map_bytes<'a>(val: &'a CborValue, key: &str) -> Option<&'a [u8]> {
    let entries = val.as_map()?;
    for (k, v) in entries {
        if k.as_text() == Some(key) {
            return v.as_bytes().map(|b| b.as_slice());
        }
    }
    None
}

fn cbor_map_int_entry<'a>(val: &'a CborValue, key: i128) -> Option<&'a CborValue> {
    let entries = val.as_map()?;
    for (k, v) in entries {
        if let Some(n) = k.as_integer() {
            if i128::from(n) == key {
                return Some(v);
            }
        }
    }
    None
}

fn parse_cose_es256_key(cose: &CborValue) -> Result<(Vec<u8>, Vec<u8>), String> {
    let kty = cbor_map_int_entry(cose, 1)
        .and_then(|v| v.as_integer())
        .map(i128::from);
    let alg = cbor_map_int_entry(cose, 3)
        .and_then(|v| v.as_integer())
        .map(i128::from);
    let crv = cbor_map_int_entry(cose, -1)
        .and_then(|v| v.as_integer())
        .map(i128::from);
    if kty != Some(2) || alg != Some(-7) || crv != Some(1) {
        return Err("only ES256 (P-256) passkeys are supported".into());
    }
    let x = cbor_map_int_entry(cose, -2)
        .and_then(|v| v.as_bytes())
        .ok_or_else(|| "missing COSE x coordinate".to_string())?;
    let y = cbor_map_int_entry(cose, -3)
        .and_then(|v| v.as_bytes())
        .ok_or_else(|| "missing COSE y coordinate".to_string())?;
    if x.len() != 32 || y.len() != 32 {
        return Err("COSE P-256 coordinates must be 32 bytes each".into());
    }
    Ok((x.to_vec(), y.to_vec()))
}

fn build_verifying_key(x: &[u8], y: &[u8]) -> Result<VerifyingKey, String> {
    let mut sec1 = Vec::with_capacity(65);
    sec1.push(0x04);
    sec1.extend_from_slice(x);
    sec1.extend_from_slice(y);
    let pt = EncodedPoint::from_bytes(&sec1).map_err(|_| "invalid P-256 point".to_string())?;
    VerifyingKey::from_encoded_point(&pt).map_err(|_| "invalid P-256 verifying key".to_string())
}

#[cfg(test)]
mod tests {
    use super::*;
    use p256::ecdsa::signature::Signer;
    use p256::ecdsa::SigningKey;

    #[test]
    fn jwt_mint_verify_and_tamper_rejected() {
        let dir = std::env::temp_dir().join(format!("t3gw-jwt-test-{}", unix_secs()));
        let _ = std::fs::remove_dir_all(&dir);
        let auth = AuthState::load(
            &dir,
            "localhost".into(),
            "http://localhost:8443".into(),
            60,
            None,
            None,
        )
        .unwrap();
        let tok = auth.mint_jwt("cred-1").unwrap();
        let claims = auth.verify_jwt(&tok).unwrap();
        assert_eq!(claims.sub, "cred-1");
        assert_eq!(claims.typ.as_deref(), Some("access"));
        assert_eq!(claims.exp - claims.iat, 60);
        let legacy = auth.issue_token("cred-1", None, 60).unwrap();
        assert!(auth.verify_jwt(&legacy).is_ok());
        let refresh = auth.issue_refresh_token("cred-1").unwrap();
        let claims = auth.verify_refresh_or_access(&refresh).unwrap();
        assert_eq!(claims.typ.as_deref(), Some("refresh"));
        assert_eq!(claims.exp - claims.iat, 604_800);
        assert!(auth.verify_jwt(&refresh).is_err());
        let expired = auth.issue_token("cred-1", Some("refresh"), 0).unwrap();
        let unknown = auth.issue_token("cred-1", Some("unknown"), 60).unwrap();
        for token in [expired, unknown] {
            assert!(auth.verify_refresh_or_access(&token).is_err());
            assert!(auth.verify_jwt(&token).is_err());
        }

        let mut tampered = tok.clone();
        tampered.pop();
        tampered.push(if tok.ends_with('a') { 'b' } else { 'a' });
        assert!(auth.verify_jwt(&tampered).is_err());

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn webauthn_es256_register_and_login_roundtrip() {
        let dir = std::env::temp_dir().join(format!("t3gw-wa-test-{}", rand::random::<u32>()));
        let _ = std::fs::remove_dir_all(&dir);
        let auth = AuthState::load(
            &dir,
            "bridge.example.test".into(),
            "https://bridge.example.test".into(),
            1800,
            None,
            None,
        )
        .unwrap();

        let signing_key = SigningKey::random(&mut rand::thread_rng());
        let verifying_key = signing_key.verifying_key();
        let pt = verifying_key.to_encoded_point(false);
        let x = pt.x().unwrap().to_vec();
        let y = pt.y().unwrap().to_vec();
        let cred_id = b"test-passkey-id-123".to_vec();
        let cred_id_b64u = URL_SAFE_NO_PAD.encode(&cred_id);

        // Build COSE ES256 key
        let cose = CborValue::Map(vec![
            (CborValue::Integer(1.into()), CborValue::Integer(2.into())),
            (CborValue::Integer(3.into()), CborValue::Integer((-7).into())),
            (CborValue::Integer((-1).into()), CborValue::Integer(1.into())),
            (CborValue::Integer((-2).into()), CborValue::Bytes(x)),
            (CborValue::Integer((-3).into()), CborValue::Bytes(y)),
        ]);
        let mut cose_bytes = Vec::new();
        ciborium::ser::into_writer(&cose, &mut cose_bytes).unwrap();

        let mut auth_data = Vec::new();
        auth_data.extend_from_slice(&Sha256::digest(b"bridge.example.test"));
        auth_data.push(0x45); // UP | UV | AT
        auth_data.extend_from_slice(&1u32.to_be_bytes());
        auth_data.extend_from_slice(&[0u8; 16]); // AAGUID
        auth_data.extend_from_slice(&(cred_id.len() as u16).to_be_bytes());
        auth_data.extend_from_slice(&cred_id);
        auth_data.extend_from_slice(&cose_bytes);

        let att_obj = CborValue::Map(vec![
            (CborValue::Text("fmt".into()), CborValue::Text("none".into())),
            (CborValue::Text("authData".into()), CborValue::Bytes(auth_data)),
            (CborValue::Text("attStmt".into()), CborValue::Map(vec![])),
        ]);
        let mut att_bytes = Vec::new();
        ciborium::ser::into_writer(&att_obj, &mut att_bytes).unwrap();

        let rt = tokio::runtime::Runtime::new().unwrap();
        rt.block_on(async {
            let reg_ch = auth
                .issue_challenge(ChallengeKind::Register, "t3bridge://auth".into(), "iPhone".into())
                .await;
            let client_json = serde_json::json!({
                "type": "webauthn.create",
                "challenge": reg_ch,
                "origin": "https://bridge.example.test"
            });
            let (jwt, redir) = auth
                .finish_registration(
                    &URL_SAFE_NO_PAD.encode(serde_json::to_vec(&client_json).unwrap()),
                    &URL_SAFE_NO_PAD.encode(&att_bytes),
                    &cred_id_b64u,
                    Some("Test Phone".into()),
                )
                .await
                .unwrap();
            assert_eq!(redir, "t3bridge://auth");
            assert!(auth.verify_jwt(&jwt).is_ok());

            // Now test login assertion
            let login_ch = auth
                .issue_challenge(ChallengeKind::Login, "t3bridge://auth".into(), String::new())
                .await;
            let login_client = serde_json::to_vec(&serde_json::json!({
                "type": "webauthn.get",
                "challenge": login_ch,
                "origin": "https://bridge.example.test"
            }))
            .unwrap();
            let mut login_auth_data = Vec::new();
            login_auth_data.extend_from_slice(&Sha256::digest(b"bridge.example.test"));
            login_auth_data.push(0x05); // UP | UV
            login_auth_data.extend_from_slice(&2u32.to_be_bytes());

            let mut msg = login_auth_data.clone();
            msg.extend_from_slice(&Sha256::digest(&login_client));
            let sig: Signature = signing_key.sign(&msg);
            let der = sig.to_der();

            let (jwt2, _) = auth
                .finish_login(
                    &cred_id_b64u,
                    &URL_SAFE_NO_PAD.encode(&login_client),
                    &URL_SAFE_NO_PAD.encode(&login_auth_data),
                    &URL_SAFE_NO_PAD.encode(der.as_bytes()),
                )
                .await
                .unwrap();
            assert!(auth.verify_jwt(&jwt2).is_ok());
        });

        let _ = std::fs::remove_dir_all(&dir);
    }

    #[test]
    fn redirect_sanitizes_unknown_schemes() {
        assert_eq!(sanitize_redirect(Some("t3bridge://auth")), "t3bridge://auth");
        assert_eq!(sanitize_redirect(Some("https://evil.example")), "t3bridge://auth");
        assert_eq!(sanitize_redirect(None), "t3bridge://auth");
    }
}
