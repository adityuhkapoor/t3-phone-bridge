use serde::{Deserialize, Serialize};

pub const FRAME_MAGIC: u8 = b'T';
pub const FRAME_VERSION: u8 = 1;
pub const FRAME_HEADER_LEN: usize = 16;

pub const FRAME_KIND_JPEG: u8 = 1;
pub const FRAME_KIND_H264: u8 = 2;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct BinaryFrameHeader {
    pub version: u8,
    pub kind: u8,
    pub flags: u8,
    pub width: u32,
    pub height: u32,
    pub reserved: u32,
}

impl BinaryFrameHeader {
    pub fn encode(&self) -> [u8; FRAME_HEADER_LEN] {
        let mut buf = [0u8; FRAME_HEADER_LEN];
        buf[0] = FRAME_MAGIC;
        buf[1] = self.version;
        buf[2] = self.kind;
        buf[3] = self.flags;
        buf[4..8].copy_from_slice(&self.width.to_le_bytes());
        buf[8..12].copy_from_slice(&self.height.to_le_bytes());
        buf[12..16].copy_from_slice(&self.reserved.to_le_bytes());
        buf
    }

    pub fn decode(data: &[u8]) -> Result<(Self, &[u8]), &'static str> {
        if data.len() < FRAME_HEADER_LEN {
            return Err("binary frame shorter than 16-byte header");
        }
        if data[0] != FRAME_MAGIC {
            return Err("invalid binary frame magic");
        }
        let version = data[1];
        if version != FRAME_VERSION {
            return Err("unsupported binary frame version");
        }
        let kind = data[2];
        if kind != FRAME_KIND_JPEG && kind != FRAME_KIND_H264 {
            return Err("unknown binary frame kind");
        }
        let flags = data[3];
        let width = u32::from_le_bytes(data[4..8].try_into().unwrap());
        let height = u32::from_le_bytes(data[8..12].try_into().unwrap());
        let reserved = u32::from_le_bytes(data[12..16].try_into().unwrap());
        Ok((
            Self {
                version,
                kind,
                flags,
                width,
                height,
                reserved,
            },
            &data[FRAME_HEADER_LEN..],
        ))
    }
}

pub fn encode_binary_frame(kind: u8, width: u32, height: u32, payload: &[u8]) -> Vec<u8> {
    let header = BinaryFrameHeader {
        version: FRAME_VERSION,
        kind,
        flags: 0,
        width,
        height,
        reserved: 0,
    };
    let mut out = Vec::with_capacity(FRAME_HEADER_LEN + payload.len());
    out.extend_from_slice(&header.encode());
    out.extend_from_slice(payload);
    out
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum PhoneToGateway {
    Hello {
        #[serde(default)]
        device: String,
        #[serde(default)]
        ios: String,
        #[serde(rename = "wdaReady", default)]
        wda_ready: bool,
        #[serde(rename = "wdaAuthorized", default)]
        wda_authorized: Option<bool>,
        #[serde(default)]
        transport: String,
    },
    HttpResp {
        id: String,
        status: u16,
        #[serde(default)]
        headers: Vec<(String, String)>,
        #[serde(default)]
        body_b64: String,
    },
    Syslog {
        #[serde(default)]
        lines: Vec<String>,
    },
    Ping {
        #[serde(default)]
        ts: u64,
    },
    Pong {
        #[serde(default)]
        ts: u64,
    },
}

#[derive(Debug, Clone, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum GatewayToPhone {
    AgentState {
        state: String,
        #[serde(default)]
        summary: String,
        #[serde(default)]
        action: String,
        #[serde(rename = "targetApp", default)]
        target_app: String,
        #[serde(default)]
        ts: u64,
    },
    HttpReq {
        id: String,
        method: String,
        path: String,
        #[serde(default)]
        headers: Vec<(String, String)>,
        #[serde(default)]
        body_b64: String,
    },
    Stop {},
    Ping {
        #[serde(default)]
        ts: u64,
    },
    Pong {
        #[serde(default)]
        ts: u64,
    },
}

#[derive(Debug, Clone)]
pub struct HttpRespData {
    pub status: u16,
    pub headers: Vec<(String, String)>,
    pub body_b64: String,
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn binary_frame_roundtrip() {
        let jpeg = vec![0xff, 0xd8, 0xff, 0xe0, 0x01, 0x02];
        let encoded = encode_binary_frame(FRAME_KIND_JPEG, 1206, 2622, &jpeg);
        let (hdr, payload) = BinaryFrameHeader::decode(&encoded).unwrap();
        assert_eq!(hdr.version, 1);
        assert_eq!(hdr.kind, FRAME_KIND_JPEG);
        assert_eq!(hdr.width, 1206);
        assert_eq!(hdr.height, 2622);
        assert_eq!(payload, jpeg.as_slice());
    }

    #[test]
    fn binary_frame_rejects_bad_magic() {
        let mut buf = encode_binary_frame(FRAME_KIND_JPEG, 10, 10, &[1, 2, 3]);
        buf[0] = b'X';
        assert!(BinaryFrameHeader::decode(&buf).is_err());
    }

    #[test]
    fn json_envelope_matches_wire_contract() {
        let req = GatewayToPhone::HttpReq {
            id: "42".into(),
            method: "POST".into(),
            path: "/session".into(),
            headers: vec![("Content-Type".into(), "application/json".into())],
            body_b64: "e30=".into(),
        };
        let s = serde_json::to_string(&req).unwrap();
        assert!(s.contains("\"type\":\"http_req\""));
        assert!(s.contains("\"id\":\"42\""));
        assert!(s.contains("\"body_b64\":\"e30=\""));

        let hello: PhoneToGateway = serde_json::from_str(
            r#"{"type":"hello","device":"iPhone","ios":"18.7.8","wdaReady":true,"transport":"loopback"}"#,
        )
        .unwrap();
        match hello {
            PhoneToGateway::Hello {
                device,
                ios,
                wda_ready,
                wda_authorized,
                transport,
            } => {
                assert_eq!(device, "iPhone");
                assert_eq!(ios, "18.7.8");
                assert!(wda_ready);
                assert_eq!(wda_authorized, None);
                assert_eq!(transport, "loopback");
            }
            _ => panic!("expected hello"),
        }

        let hello_unauth: PhoneToGateway = serde_json::from_str(
            r#"{"type":"hello","device":"iPhone","ios":"18.7.8","wdaReady":false,"wdaAuthorized":false,"transport":"inproc_unauth"}"#,
        )
        .unwrap();
        match hello_unauth {
            PhoneToGateway::Hello {
                wda_ready,
                wda_authorized,
                transport,
                ..
            } => {
                assert!(!wda_ready);
                assert_eq!(wda_authorized, Some(false));
                assert_eq!(transport, "inproc_unauth");
            }
            _ => panic!("expected hello"),
        }
    }
}
