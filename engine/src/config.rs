// SPDX-License-Identifier: MIT

//! Parsing and validation of the `EngineConfig` JSON document.
//!
//! The document is walked by hand instead of derived: serde's type-mismatch
//! messages quote the offending value, and those messages end up in
//! `error_out` and in logs. Nothing here ever echoes a value back.

use std::collections::HashSet;
use std::fmt;
use std::net::SocketAddr;

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use gotatun::x25519::{PublicKey, StaticSecret};
use ipnetwork::IpNetwork;
use serde_json::Value;
use zeroize::{Zeroize, Zeroizing};

pub const DEFAULT_MTU: u16 = 1420;
pub const MIN_MTU: u16 = 68;
/// GotaTun's packet buffers are 4096 bytes and a data message adds 32.
pub const MAX_MTU: u16 = 4096 - 32;

pub const KEY_LEN: usize = 32;

/// A validated `EngineConfig`.
pub struct EngineConfig {
    pub private_key: StaticSecret,
    /// As requested; 0 means "pick an ephemeral port".
    pub listen_port: u16,
    pub mtu: u16,
    /// Interface the UDP socket is bound to; 0 for none.
    pub bind_interface: u32,
    pub peers: Vec<PeerConfig>,
}

pub struct PeerConfig {
    pub public_key: PublicKey,
    pub preshared_key: Option<Zeroizing<[u8; KEY_LEN]>>,
    pub endpoint: Option<SocketAddr>,
    /// Network-normalized, deduplicated, sorted.
    pub allowed_ips: Vec<IpNetwork>,
    pub keepalive: Option<u16>,
}

impl EngineConfig {
    pub fn public_key(&self) -> PublicKey {
        PublicKey::from(&self.private_key)
    }
}

// Hand-written so that a stray `{:?}` can never print key material.
impl fmt::Debug for EngineConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("EngineConfig")
            .field("private_key", &"<redacted>")
            .field("listen_port", &self.listen_port)
            .field("mtu", &self.mtu)
            .field("bind_interface", &self.bind_interface)
            .field("peers", &self.peers)
            .finish()
    }
}

impl fmt::Debug for PeerConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PeerConfig")
            .field("public_key", &encode_key(self.public_key.as_bytes()))
            .field(
                "preshared_key",
                &self.preshared_key.as_ref().map(|_| "<redacted>"),
            )
            .field("endpoint", &self.endpoint)
            .field("allowed_ips", &self.allowed_ips)
            .field("keepalive", &self.keepalive)
            .finish()
    }
}

/// Why a config document was rejected. The message never contains key material.
fn invalid(path: &str, problem: impl fmt::Display) -> String {
    format!("{path}: {problem}")
}

pub fn encode_key(bytes: &[u8; KEY_LEN]) -> String {
    BASE64.encode(bytes)
}

/// Parse and validate an `EngineConfig` document.
pub fn parse(json: &str) -> Result<EngineConfig, String> {
    // Parsing into `Value` can only fail on syntax, and syntax errors carry a
    // position, not content.
    let mut doc: Value =
        serde_json::from_str(json).map_err(|e| format!("config is not valid JSON: {e}"))?;
    // Not `?`: a rejected document holds keys too and has to reach the scrub.
    let result = parse_document(&doc);
    scrub(&mut doc);
    result
}

/// Wipe every string in the parsed tree; some of them are keys.
fn scrub(value: &mut Value) {
    match value {
        Value::String(s) => s.zeroize(),
        Value::Array(items) => items.iter_mut().for_each(scrub),
        Value::Object(map) => map.values_mut().for_each(scrub),
        _ => {}
    }
}

fn parse_document(doc: &Value) -> Result<EngineConfig, String> {
    let Value::Object(root) = doc else {
        return Err("config: expected a JSON object".into());
    };

    let private_key = match present(root.get("private_key")) {
        Some(v) => {
            // `from` takes the array by value; wipe the copy it was made from.
            let mut bytes = *parse_key("private_key", v)?;
            let key = StaticSecret::from(bytes);
            bytes.zeroize();
            key
        }
        None => return Err(invalid("private_key", "missing")),
    };

    let listen_port = match present(root.get("listen_port")) {
        Some(v) => parse_u16("listen_port", v)?,
        None => 0,
    };

    let mtu = match present(root.get("mtu")) {
        Some(v) => parse_u16("mtu", v)?,
        None => DEFAULT_MTU,
    };
    if !(MIN_MTU..=MAX_MTU).contains(&mtu) {
        return Err(invalid(
            "mtu",
            format_args!("{mtu} is outside the supported range {MIN_MTU}..={MAX_MTU}"),
        ));
    }

    let bind_interface = match present(root.get("bind_interface_index")) {
        Some(v) => v
            .as_u64()
            .and_then(|n| u32::try_from(n).ok())
            .ok_or_else(|| invalid("bind_interface_index", "expected an interface index"))?,
        None => 0,
    };

    let mut peers = Vec::new();
    match present(root.get("peers")) {
        None => {}
        Some(Value::Array(items)) => {
            let mut seen = HashSet::with_capacity(items.len());
            for (index, item) in items.iter().enumerate() {
                let path = format!("peers[{index}]");
                let peer = parse_peer(&path, item)?;
                if !seen.insert(peer.public_key) {
                    return Err(invalid(
                        &format!("{path}.public_key"),
                        "duplicates an earlier peer",
                    ));
                }
                peers.push(peer);
            }
        }
        Some(_) => return Err(invalid("peers", "expected an array")),
    }
    Ok(EngineConfig {
        private_key,
        listen_port,
        mtu,
        bind_interface,
        peers,
    })
}

fn parse_peer(path: &str, value: &Value) -> Result<PeerConfig, String> {
    let Value::Object(peer) = value else {
        return Err(invalid(path, "expected an object"));
    };
    let field = |name: &str| format!("{path}.{name}");

    let public_key = match present(peer.get("public_key")) {
        Some(v) => PublicKey::from(*parse_key(&field("public_key"), v)?),
        None => return Err(invalid(&field("public_key"), "missing")),
    };

    let preshared_key = present(peer.get("preshared_key"))
        .map(|v| parse_key(&field("preshared_key"), v))
        .transpose()?;

    let endpoint = present(peer.get("endpoint"))
        .map(|v| parse_endpoint(&field("endpoint"), v))
        .transpose()?;

    let mut allowed_ips = Vec::new();
    match present(peer.get("allowed_ips")) {
        None => {}
        Some(Value::Array(items)) => {
            for (index, item) in items.iter().enumerate() {
                let path = format!("{path}.allowed_ips[{index}]");
                allowed_ips.push(parse_cidr(&path, item)?);
            }
        }
        Some(_) => return Err(invalid(&field("allowed_ips"), "expected an array")),
    }
    // Canonical order makes "did the allowed IPs change" a plain comparison.
    allowed_ips.sort();
    allowed_ips.dedup();

    // 0 means "off", as in wg(8).
    let keepalive = match present(peer.get("persistent_keepalive")) {
        Some(v) => Some(parse_u16(&field("persistent_keepalive"), v)?).filter(|&secs| secs != 0),
        None => None,
    };

    Ok(PeerConfig {
        public_key,
        preshared_key,
        endpoint,
        allowed_ips,
        keepalive,
    })
}

/// Optional fields may be absent or null.
fn present(value: Option<&Value>) -> Option<&Value> {
    value.filter(|v| !v.is_null())
}

fn parse_u16(path: &str, value: &Value) -> Result<u16, String> {
    value
        .as_u64()
        .and_then(|n| u16::try_from(n).ok())
        .ok_or_else(|| invalid(path, "expected an integer between 0 and 65535"))
}

fn parse_key(path: &str, value: &Value) -> Result<Zeroizing<[u8; KEY_LEN]>, String> {
    let Value::String(text) = value else {
        return Err(invalid(path, "expected a base64 string"));
    };
    // 32 bytes are always exactly 44 base64 characters with padding.
    if text.len() != 44 {
        return Err(invalid(
            path,
            "expected 44 base64 characters (a 32-byte key)",
        ));
    }
    // One spare byte: the decoder's length estimate for 44 characters is 33.
    let mut buf = Zeroizing::new([0u8; KEY_LEN + 1]);
    match BASE64.decode_slice(text.as_bytes(), &mut buf[..]) {
        Ok(KEY_LEN) => {}
        Ok(_) => return Err(invalid(path, "does not decode to 32 bytes")),
        Err(_) => return Err(invalid(path, "is not valid base64")),
    }
    let mut key = Zeroizing::new([0u8; KEY_LEN]);
    key.copy_from_slice(&buf[..KEY_LEN]);
    Ok(key)
}

fn parse_endpoint(path: &str, value: &Value) -> Result<SocketAddr, String> {
    let Value::String(text) = value else {
        return Err(invalid(path, "expected a string"));
    };
    let addr: SocketAddr = text.parse().map_err(|_| {
        invalid(
            path,
            "expected a literal \"ip:port\" or \"[ipv6]:port\" (hostnames are not resolved here)",
        )
    })?;
    if addr.port() == 0 {
        return Err(invalid(path, "port must not be 0"));
    }
    if addr.ip().is_unspecified() {
        return Err(invalid(
            path,
            "address must not be unspecified (0.0.0.0 or ::)",
        ));
    }
    Ok(addr)
}

fn parse_cidr(path: &str, value: &Value) -> Result<IpNetwork, String> {
    let Value::String(text) = value else {
        return Err(invalid(path, "expected a CIDR string"));
    };
    let bad = || {
        invalid(
            path,
            "expected a CIDR such as \"10.0.0.0/24\" or \"fd00::/64\"",
        )
    };
    // A bare address is a host route, as in wg(8).
    let network: IpNetwork = text.parse().map_err(|_| bad())?;
    // Clear host bits so "10.0.0.1/24" and "10.0.0.0/24" are the same route.
    IpNetwork::new(network.network(), network.prefix()).map_err(|_| bad())
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    const KEY_A: &str = "AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=";
    const KEY_B: &str = "ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=";
    const KEY_C: &str = "QEFCQ0RFRkdISUpLTE1OT1BRUlNUVVZXWFlaW1xdXl8=";

    fn err(doc: serde_json::Value) -> String {
        parse(&doc.to_string()).unwrap_err()
    }

    #[test]
    fn full_document() {
        let config = parse(
            &json!({
                "private_key": KEY_A,
                "listen_port": 51820,
                "mtu": 1380,
                "future_field": {"ignored": true},
                "peers": [{
                    "public_key": KEY_B,
                    "preshared_key": KEY_C,
                    "endpoint": "203.0.113.7:51820",
                    "allowed_ips": ["10.0.0.9/24", "fd00::1/64", "10.0.0.0/24", "192.0.2.1"],
                    "persistent_keepalive": 25,
                    "also_ignored": 1
                }, {
                    "public_key": KEY_C,
                    "endpoint": "[2001:db8::1]:51820",
                    "allowed_ips": []
                }]
            })
            .to_string(),
        )
        .unwrap();

        assert_eq!(config.listen_port, 51820);
        assert_eq!(config.mtu, 1380);
        assert_eq!(config.bind_interface, 0);
        assert_eq!(config.private_key.to_bytes()[..4], [0, 1, 2, 3]);
        assert_eq!(config.peers.len(), 2);

        let peer = &config.peers[0];
        assert_eq!(encode_key(peer.public_key.as_bytes()), KEY_B);
        assert_eq!(
            encode_key(peer.preshared_key.as_ref().unwrap()),
            KEY_C.to_string()
        );
        assert_eq!(peer.endpoint, Some("203.0.113.7:51820".parse().unwrap()));
        assert_eq!(peer.keepalive, Some(25));
        // Host bits cleared, duplicates folded, bare address is a /32.
        let ips: Vec<String> = peer.allowed_ips.iter().map(|n| n.to_string()).collect();
        assert_eq!(ips, ["10.0.0.0/24", "192.0.2.1/32", "fd00::/64"]);

        let peer = &config.peers[1];
        assert_eq!(peer.endpoint, Some("[2001:db8::1]:51820".parse().unwrap()));
        assert!(peer.preshared_key.is_none());
        assert!(peer.keepalive.is_none());
    }

    #[test]
    fn optional_fields_absent_or_null() {
        for doc in [
            json!({"private_key": KEY_A}),
            json!({"private_key": KEY_A, "listen_port": null, "mtu": null, "peers": null}),
            json!({"private_key": KEY_A, "listen_port": 0, "peers": []}),
        ] {
            let config = parse(&doc.to_string()).unwrap();
            assert_eq!(config.listen_port, 0);
            assert_eq!(config.mtu, DEFAULT_MTU);
            assert!(config.peers.is_empty());
        }

        let config = parse(
            &json!({"private_key": KEY_A, "peers": [{
                "public_key": KEY_B, "preshared_key": null, "endpoint": null,
                "allowed_ips": null, "persistent_keepalive": null
            }]})
            .to_string(),
        )
        .unwrap();
        let peer = &config.peers[0];
        assert!(peer.preshared_key.is_none() && peer.endpoint.is_none());
        assert!(peer.allowed_ips.is_empty() && peer.keepalive.is_none());
    }

    #[test]
    fn keepalive_zero_is_off() {
        let config = parse(
            &json!({"private_key": KEY_A, "peers": [
                {"public_key": KEY_B, "persistent_keepalive": 0}
            ]})
            .to_string(),
        )
        .unwrap();
        assert_eq!(config.peers[0].keepalive, None);
    }

    #[test]
    fn rejects_bad_json_and_shapes() {
        assert!(
            parse("{")
                .unwrap_err()
                .starts_with("config is not valid JSON")
        );
        assert_eq!(err(json!([1, 2])), "config: expected a JSON object");
        assert_eq!(err(json!({})), "private_key: missing");
        assert_eq!(
            err(json!({"private_key": KEY_A, "peers": {}})),
            "peers: expected an array"
        );
        assert_eq!(
            err(json!({"private_key": KEY_A, "peers": [7]})),
            "peers[0]: expected an object"
        );
        assert_eq!(
            err(json!({"private_key": KEY_A, "peers": [{}]})),
            "peers[0].public_key: missing"
        );
    }

    #[test]
    fn rejects_bad_keys() {
        assert_eq!(
            err(json!({"private_key": 5})),
            "private_key: expected a base64 string"
        );
        assert_eq!(
            err(json!({"private_key": "c2hvcnQ="})),
            "private_key: expected 44 base64 characters (a 32-byte key)"
        );
        let not_base64 = "!".repeat(44);
        assert_eq!(
            err(json!({"private_key": not_base64})),
            "private_key: is not valid base64"
        );
        // 44 characters without padding decode to 33 bytes.
        let unpadded = "A".repeat(44);
        assert!(err(json!({"private_key": unpadded})).starts_with("private_key: "));
        assert_eq!(
            err(json!({"private_key": KEY_A, "peers": [
                {"public_key": KEY_B, "preshared_key": "x"}
            ]})),
            "peers[0].preshared_key: expected 44 base64 characters (a 32-byte key)"
        );
    }

    #[test]
    fn rejects_duplicate_peers() {
        assert_eq!(
            err(json!({"private_key": KEY_A, "peers": [
                {"public_key": KEY_B}, {"public_key": KEY_C}, {"public_key": KEY_B}
            ]})),
            "peers[2].public_key: duplicates an earlier peer"
        );
    }

    #[test]
    fn interface_index_is_optional() {
        for (value, expected) in [(json!(14), 14), (json!(0), 0), (json!(null), 0)] {
            let document = json!({"private_key": KEY_A, "bind_interface_index": value});
            assert_eq!(
                parse(&document.to_string()).unwrap().bind_interface,
                expected
            );
        }
        for bad in [json!(-1), json!(4294967296u64), json!("en0"), json!(1.5)] {
            assert_eq!(
                err(json!({"private_key": KEY_A, "bind_interface_index": bad})),
                "bind_interface_index: expected an interface index"
            );
        }
    }

    #[test]
    fn rejects_bad_numbers() {
        for bad in [json!(65536), json!(-1), json!(1.5), json!("51820")] {
            assert_eq!(
                err(json!({"private_key": KEY_A, "listen_port": bad})),
                "listen_port: expected an integer between 0 and 65535"
            );
        }
        assert_eq!(
            err(json!({"private_key": KEY_A, "mtu": 9000})),
            "mtu: 9000 is outside the supported range 68..=4064"
        );
        assert_eq!(
            err(json!({"private_key": KEY_A, "mtu": 0})),
            "mtu: 0 is outside the supported range 68..=4064"
        );
        assert_eq!(
            err(json!({"private_key": KEY_A, "peers": [
                {"public_key": KEY_B, "persistent_keepalive": 70000}
            ]})),
            "peers[0].persistent_keepalive: expected an integer between 0 and 65535"
        );
    }

    #[test]
    fn rejects_bad_endpoints() {
        let with_endpoint = |endpoint: serde_json::Value| {
            err(json!({"private_key": KEY_A, "peers": [
                {"public_key": KEY_B, "endpoint": endpoint}
            ]}))
        };
        for bad in ["vpn.example.com:51820", "203.0.113.7", "2001:db8::1:51820"] {
            assert!(
                with_endpoint(json!(bad)).starts_with("peers[0].endpoint: expected a literal"),
                "{bad}"
            );
        }
        assert_eq!(
            with_endpoint(json!("203.0.113.7:0")),
            "peers[0].endpoint: port must not be 0"
        );
        assert!(with_endpoint(json!("0.0.0.0:51820")).contains("must not be unspecified"));
        assert_eq!(
            with_endpoint(json!(51820)),
            "peers[0].endpoint: expected a string"
        );
    }

    #[test]
    fn rejects_bad_allowed_ips() {
        let with_ips = |ips: serde_json::Value| {
            err(json!({"private_key": KEY_A, "peers": [
                {"public_key": KEY_B, "allowed_ips": ips}
            ]}))
        };
        assert_eq!(
            with_ips(json!("10.0.0.0/24")),
            "peers[0].allowed_ips: expected an array"
        );
        for bad in ["10.0.0.0/33", "fd00::/129", "10.0.0/24", "", "example/8"] {
            assert!(
                with_ips(json!(["10.0.0.0/8", bad]))
                    .starts_with("peers[0].allowed_ips[1]: expected a CIDR such as"),
                "{bad}"
            );
        }
        assert_eq!(
            with_ips(json!([42])),
            "peers[0].allowed_ips[0]: expected a CIDR string"
        );
    }

    #[test]
    fn accepts_default_routes() {
        let config = parse(
            &json!({"private_key": KEY_A, "peers": [
                {"public_key": KEY_B, "allowed_ips": ["0.0.0.0/0", "::/0"]}
            ]})
            .to_string(),
        )
        .unwrap();
        assert_eq!(config.peers[0].allowed_ips.len(), 2);
    }

    /// Secrets must not leak through errors or Debug, whichever field they sit in.
    #[test]
    fn secrets_never_echoed() {
        let secret = "c2VjcmV0LXNlY3JldC1zZWNyZXQtc2VjcmV0LXNlY3I=";
        let almost = &secret[..43];
        let cases = [
            json!({"private_key": almost}),
            json!({"private_key": [secret]}),
            json!({"private_key": secret, "listen_port": secret}),
            json!({"private_key": secret, "mtu": secret}),
            json!({"private_key": secret, "peers": secret}),
            json!({"private_key": secret, "peers": [secret]}),
            json!({"private_key": secret, "peers": [{"public_key": KEY_B, "preshared_key": almost}]}),
            json!({"private_key": secret, "peers": [{"public_key": KEY_B, "endpoint": secret}]}),
            json!({"private_key": secret, "peers": [{"public_key": KEY_B, "allowed_ips": [secret]}]}),
            json!({"private_key": secret, "peers": [{"public_key": KEY_B, "persistent_keepalive": secret}]}),
        ];
        for doc in cases {
            let message = err(doc);
            assert!(!message.contains(almost), "{message}");
        }
        // Truncated documents fail on syntax, which reports a position only.
        let text = json!({"private_key": secret}).to_string();
        let message = parse(&text[..text.len() - 3]).unwrap_err();
        assert!(!message.contains(&secret[..8]), "{message}");

        let config = parse(
            &json!({"private_key": secret, "peers": [
                {"public_key": KEY_B, "preshared_key": secret}
            ]})
            .to_string(),
        )
        .unwrap();
        let debug = format!("{config:?}");
        assert!(!debug.contains(secret), "{debug}");
        assert!(debug.contains("<redacted>") && debug.contains(KEY_B));
    }
}
