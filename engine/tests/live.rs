// SPDX-License-Identifier: MIT

//! Live test against a real WireGuard server, using a wg-quick client config
//! that you supply at run time. Nothing about that config is stored here, and
//! nothing from it is printed: no keys, no endpoint, no addresses.
//!
//!   OXTUN_LIVE_CONF=/path/to/client.conf \
//!       cargo test --release --test live -- --ignored --nocapture
//!
//! Optional:
//!   OXTUN_LIVE_PING=<ipv4>      host to ping (default: first host of the
//!                               first IPv4 AllowedIPs network)
//!   OXTUN_LIVE_IDLE_SECS=<n>    length of the idle/keepalive check
//!                               (default 150, 0 skips it)
//!   OXTUN_LIVE_LOG=1            also print the engine's log of the idle
//!                               period, with addresses and keys blanked
//!
//! The engine runs on a socketpair instead of a utun, so the test needs no
//! root and touches no interface, route or DNS setting of this machine. It is
//! a polite client: a few dozen pings and one short paced burst.

mod common;
mod reference;

use std::net::{IpAddr, Ipv4Addr, SocketAddr, ToSocketAddrs};
use std::time::{Duration, Instant};

use common::*;
use serde_json::{Value, json};

const CONF_VAR: &str = "OXTUN_LIVE_CONF";
const PING_VAR: &str = "OXTUN_LIVE_PING";
const IDLE_VAR: &str = "OXTUN_LIVE_IDLE_SECS";
const LOG_VAR: &str = "OXTUN_LIVE_LOG";
// Diagnostics for studying an idle session; see the README.
const QUICK_VAR: &str = "OXTUN_LIVE_QUICK";
const ECHO_VAR: &str = "OXTUN_LIVE_ECHO";
const ACTIVE_VAR: &str = "OXTUN_LIVE_ACTIVE";
const KEEPALIVE_VAR: &str = "OXTUN_LIVE_KEEPALIVE";
const WIRETAP_VAR: &str = "OXTUN_LIVE_WIRETAP";
const REFERENCE_VAR: &str = "OXTUN_LIVE_REFERENCE";
const BIND_VAR: &str = "OXTUN_LIVE_BIND_IF";

/// Roughly three of WireGuard's 5 second handshake attempts.
const HANDSHAKE_TIMEOUT: Duration = Duration::from_secs(17);
const PING_TIMEOUT: Duration = Duration::from_secs(2);
const PING_ID: u16 = 0x7767;

/// The parts of a wg-quick file the engine needs.
struct LiveConfig {
    private_key: String,
    address: Ipv4Addr,
    mtu: u16,
    public_key: String,
    preshared_key: Option<String>,
    endpoint_host: String,
    endpoint_port: u16,
    allowed_ips: Vec<String>,
    keepalive: Option<u16>,
}

/// A minimal wg-quick parser: one interface, the first peer.
/// Errors name the field, never its value.
fn parse_wg_quick(text: &str) -> Result<LiveConfig, String> {
    let mut section = String::new();
    let mut peers_seen = 0;
    let mut private_key = None;
    let mut address = None;
    let mut mtu = 1420;
    let mut public_key = None;
    let mut preshared_key = None;
    let mut endpoint = None;
    let mut allowed_ips = Vec::new();
    let mut keepalive = None;

    for line in text.lines() {
        let line = line.split('#').next().unwrap_or("").trim();
        if line.is_empty() {
            continue;
        }
        if line.starts_with('[') {
            section = line.to_ascii_lowercase();
            if section == "[peer]" {
                peers_seen += 1;
            }
            continue;
        }
        let Some((key, value)) = line.split_once('=') else {
            return Err("a line is neither a section nor key = value".into());
        };
        let (key, value) = (key.trim().to_ascii_lowercase(), value.trim());
        match (section.as_str(), key.as_str()) {
            ("[interface]", "privatekey") => private_key = Some(value.to_owned()),
            ("[interface]", "address") => {
                // The first IPv4 address; the prefix length is irrelevant here.
                address = address.or(value
                    .split(',')
                    .filter_map(|a| a.trim().split('/').next()?.parse::<Ipv4Addr>().ok())
                    .next());
            }
            ("[interface]", "mtu") => mtu = value.parse().map_err(|_| "MTU is not a number")?,
            ("[peer]", _) if peers_seen > 1 => {}
            ("[peer]", "publickey") => public_key = Some(value.to_owned()),
            ("[peer]", "presharedkey") => preshared_key = Some(value.to_owned()),
            ("[peer]", "endpoint") => {
                let (host, port) = value.rsplit_once(':').ok_or("Endpoint has no port")?;
                let port = port.parse().map_err(|_| "Endpoint port is not a number")?;
                endpoint = Some((host.trim_matches(['[', ']']).to_owned(), port));
            }
            ("[peer]", "allowedips") => {
                allowed_ips.extend(value.split(',').map(|ip| ip.trim().to_owned()));
            }
            ("[peer]", "persistentkeepalive") => {
                keepalive = Some(
                    value
                        .parse()
                        .map_err(|_| "PersistentKeepalive is not a number")?,
                );
            }
            _ => {} // DNS, ListenPort, PostUp, ...: not the engine's business
        }
    }

    let (endpoint_host, endpoint_port) = endpoint.ok_or("no Endpoint in [Peer]")?;
    Ok(LiveConfig {
        private_key: private_key.ok_or("no PrivateKey in [Interface]")?,
        address: address.ok_or("no IPv4 Address in [Interface]")?,
        mtu,
        public_key: public_key.ok_or("no PublicKey in [Peer]")?,
        preshared_key,
        endpoint_host,
        endpoint_port,
        allowed_ips,
        keepalive,
    })
}

impl LiveConfig {
    fn engine_config(&self, endpoint: SocketAddr) -> Value {
        let mut peer = json!({
            "public_key": self.public_key,
            "endpoint": endpoint.to_string(),
            "allowed_ips": self.allowed_ips,
        });
        if let Some(key) = &self.preshared_key {
            peer["preshared_key"] = json!(key);
        }
        if let Some(secs) = self.keepalive {
            peer["persistent_keepalive"] = json!(secs);
        }
        let mut config =
            json!({ "private_key": self.private_key, "mtu": self.mtu, "peers": [peer] });
        // An interface name; the engine wants its index.
        if let Ok(name) = std::env::var(BIND_VAR) {
            let name = std::ffi::CString::new(name).expect("interface name");
            let index = unsafe { libc::if_nametoindex(name.as_ptr()) };
            assert_ne!(index, 0, "{BIND_VAR} names no interface");
            config["bind_interface_index"] = json!(index);
        }
        config
    }

    /// `OXTUN_LIVE_PING`, or the first host of the first IPv4 allowed network.
    fn ping_target(&self) -> Result<Ipv4Addr, String> {
        if let Ok(target) = std::env::var(PING_VAR) {
            return target
                .parse()
                .map_err(|_| format!("{PING_VAR} is not an IPv4 address"));
        }
        self.allowed_ips
            .iter()
            .filter_map(|cidr| {
                let (addr, prefix) = cidr.split_once('/').unwrap_or((cidr, "32"));
                let addr: Ipv4Addr = addr.parse().ok()?;
                let prefix: u32 = prefix.parse().ok()?;
                if prefix == 0 || prefix > 30 {
                    return None; // a default route or a host route has no ".1"
                }
                let network = u32::from(addr) & (u32::MAX << (32 - prefix));
                Some(Ipv4Addr::from(network + 1))
            })
            .next()
            .ok_or_else(|| format!("no usable IPv4 network in AllowedIPs; set {PING_VAR}"))
    }
}

/// The live session: one engine, one peer, and a ping sequence counter.
struct Live {
    tunnel: Tunnel,
    source: Ipv4Addr,
    target: Ipv4Addr,
    sequence: u16,
}

#[derive(Default)]
struct PingSummary {
    sent: u32,
    rtts: Vec<Duration>,
}

impl PingSummary {
    fn describe(&self) -> String {
        let received = self.rtts.len() as u32;
        let loss = 100.0 * f64::from(self.sent - received) / f64::from(self.sent.max(1));
        if self.rtts.is_empty() {
            return format!("{} sent, 0 received, 100% loss", self.sent);
        }
        let ms = |d: &Duration| d.as_secs_f64() * 1000.0;
        let min = self.rtts.iter().map(ms).fold(f64::MAX, f64::min);
        let max = self.rtts.iter().map(ms).fold(0.0, f64::max);
        let avg = self.rtts.iter().map(ms).sum::<f64>() / self.rtts.len() as f64;
        format!(
            "{} sent, {received} received, {loss:.0}% loss, rtt min/avg/max {min:.1}/{avg:.1}/{max:.1} ms",
            self.sent
        )
    }
}

impl Live {
    /// The single peer's stats. Holds the endpoint and key: never print it.
    fn peer(&self) -> Value {
        self.tunnel.stats()["peers"][0].clone()
    }

    fn handshake_age(&self) -> Option<u64> {
        let peer = self.peer();
        if peer["has_session"] != true {
            return None;
        }
        peer["last_handshake_age_secs"].as_u64()
    }

    fn counters(&self) -> (u64, u64) {
        let peer = self.peer();
        (
            peer["rx_bytes"].as_u64().unwrap_or(0),
            peer["tx_bytes"].as_u64().unwrap_or(0),
        )
    }

    fn wait_for_handshake(&self, timeout: Duration) -> Option<Duration> {
        let started = Instant::now();
        while started.elapsed() < timeout {
            if self.handshake_age().is_some() {
                return Some(started.elapsed());
            }
            std::thread::sleep(Duration::from_millis(10));
        }
        None
    }

    /// One echo request with `size` payload bytes; the round-trip time if the
    /// matching reply comes back out of the fake utun in time.
    fn ping(&mut self, size: usize, timeout: Duration) -> Option<Duration> {
        self.sequence = self.sequence.wrapping_add(1);
        let body = payload(self.sequence.into(), size);
        let request = icmp_echo_request(self.source, self.target, PING_ID, self.sequence, &body);
        let sent = Instant::now();
        self.tunnel.utun.send(&request);

        while let Some(remaining) = timeout.checked_sub(sent.elapsed()) {
            let Some(reply) = self.tunnel.utun.recv(remaining) else {
                break;
            };
            // Anything else the remote network sends our way is ignored.
            let is_ours = reply.len() == request.len()
                && reply[0] == 0x45
                && reply[9] == 1
                && reply[20] == 0
                && reply[12..16] == self.target.octets()
                && reply[16..20] == self.source.octets()
                && reply[24..] == request[24..];
            if is_ours {
                assert!(
                    checksum_is_valid(&reply[..20]),
                    "reply has a bad IPv4 checksum"
                );
                assert!(
                    checksum_is_valid(&reply[20..]),
                    "reply has a bad ICMP checksum"
                );
                return Some(sent.elapsed());
            }
        }
        None
    }

    fn ping_series(&mut self, count: u32, size: usize, interval: Duration) -> PingSummary {
        let mut summary = PingSummary::default();
        for _ in 0..count {
            let started = Instant::now();
            summary.sent += 1;
            summary.rtts.extend(self.ping(size, PING_TIMEOUT));
            std::thread::sleep(interval.saturating_sub(started.elapsed()));
        }
        summary
    }

    /// Ping until one reply arrives; how long that took.
    fn time_to_traffic(&mut self, timeout: Duration) -> Option<Duration> {
        let started = Instant::now();
        while started.elapsed() < timeout {
            if self.ping(56, Duration::from_millis(500)).is_some() {
                return Some(started.elapsed());
            }
        }
        None
    }

    /// After a lifecycle step: traffic must come back, then five clean pings.
    fn expect_traffic(&mut self, step: &str) {
        let resumed = self
            .time_to_traffic(HANDSHAKE_TIMEOUT)
            .unwrap_or_else(|| panic!("{step}: no echo reply within {HANDSHAKE_TIMEOUT:?}"));
        let series = self.ping_series(5, 56, Duration::from_millis(200));
        println!(
            "{step}: traffic back after {:.0} ms; {}",
            resumed.as_secs_f64() * 1000.0,
            series.describe()
        );
        assert!(series.rtts.len() >= 4, "{step}: pings lost after recovery");
    }
}

/// When, whether outbound, message type, length.
type Seen = std::sync::Arc<std::sync::Mutex<Vec<(Instant, bool, u8, usize)>>>;

/// A local UDP relay in front of the server that notes the kind, size and
/// time of every datagram in both directions, and nothing else.
struct Wiretap {
    address: SocketAddr,
    seen: Seen,
}

impl Wiretap {
    fn start(server: SocketAddr) -> Wiretap {
        use std::net::UdpSocket;
        let inner = UdpSocket::bind("127.0.0.1:0").expect("wiretap: bind");
        let outer = UdpSocket::bind(if server.is_ipv4() {
            "0.0.0.0:0"
        } else {
            "[::]:0"
        })
        .expect("wiretap: bind");
        outer.connect(server).expect("wiretap: connect");
        let address = inner.local_addr().expect("wiretap: address");
        let seen = std::sync::Arc::new(std::sync::Mutex::new(Vec::new()));
        let client = std::sync::Arc::new(std::sync::Mutex::new(None::<SocketAddr>));
        {
            let (inner, outer, seen, client) = (
                inner.try_clone().unwrap(),
                outer.try_clone().unwrap(),
                seen.clone(),
                client.clone(),
            );
            std::thread::spawn(move || {
                let mut buffer = [0u8; 2048];
                while let Ok((n, from)) = inner.recv_from(&mut buffer) {
                    *client.lock().unwrap() = Some(from);
                    seen.lock()
                        .unwrap()
                        .push((Instant::now(), true, buffer[0], n));
                    let _ = outer.send(&buffer[..n]);
                }
            });
        }
        {
            let seen = seen.clone();
            std::thread::spawn(move || {
                let mut buffer = [0u8; 2048];
                while let Ok(n) = outer.recv(&mut buffer) {
                    seen.lock()
                        .unwrap()
                        .push((Instant::now(), false, buffer[0], n));
                    if let Some(to) = *client.lock().unwrap() {
                        let _ = inner.send_to(&buffer[..n], to);
                    }
                }
            });
        }
        Wiretap { address, seen }
    }

    fn print_since(&self, since: Instant) {
        for &(at, outbound, kind, len) in self.seen.lock().unwrap().iter() {
            if at < since {
                continue;
            }
            let what = match (kind, len) {
                (1, _) => "handshake initiation".to_owned(),
                (2, _) => "handshake response".to_owned(),
                (3, _) => "cookie reply".to_owned(),
                (4, 32) => "keepalive".to_owned(),
                (4, _) => format!("data, {} B of payload", len - 32),
                _ => "unknown".to_owned(),
            };
            println!(
                "  +{:6.2}s wire {} {what} ({len} B)",
                at.duration_since(since).as_secs_f64(),
                if outbound {
                    "us -> server:"
                } else {
                    "server -> us:"
                },
            );
        }
    }
}

/// What an inbound packet is, without any address.
fn describe_packet(packet: &[u8], our_address: Ipv4Addr) -> String {
    if packet.first().map(|b| b >> 4) != Some(4) || packet.len() < 20 {
        return format!("{} bytes, not IPv4", packet.len());
    }
    let destination = Ipv4Addr::new(packet[16], packet[17], packet[18], packet[19]);
    let to = if destination == our_address {
        "to our address"
    } else if destination.is_broadcast() || destination.octets()[3] == 255 {
        "to a broadcast address"
    } else if destination.is_multicast() {
        "to a multicast address"
    } else {
        "to another address"
    };
    let header = usize::from(packet[0] & 0x0f) * 4;
    let detail = match (packet[9], packet.get(header), packet.get(header + 1)) {
        (1, Some(kind), Some(code)) => format!("ICMP type {kind} code {code}"),
        (6, ..) => "TCP".to_owned(),
        (17, ..) => match packet.get(header..header + 4) {
            Some(ports) => format!(
                "UDP port {} -> {}",
                u16::from_be_bytes([ports[0], ports[1]]),
                u16::from_be_bytes([ports[2], ports[3]])
            ),
            None => "UDP".to_owned(),
        },
        (protocol, ..) => format!("IP protocol {protocol}"),
    };
    format!("{} bytes, {detail}, {to}", packet.len())
}

/// The echo reply a host owning `our_address` would send, if `packet` is an
/// echo request to it.
fn echo_reply_for(packet: &[u8], our_address: Ipv4Addr) -> Option<Vec<u8>> {
    let is_request = packet.len() >= 28
        && packet[0] == 0x45
        && packet[9] == 1
        && packet[20] == 8
        && packet[16..20] == our_address.octets();
    if !is_request {
        return None;
    }
    let mut reply = packet.to_vec();
    reply.copy_within(12..16, 16);
    reply[12..16].copy_from_slice(&packet[16..20]);
    reply[20] = 0;
    // Type 8 became 0: fix the ICMP checksum incrementally.
    let sum = u16::from_be_bytes([reply[22], reply[23]]);
    let (adjusted, carry) = sum.overflowing_add(0x0800);
    reply[22..24].copy_from_slice(&(adjusted + u16::from(carry)).to_be_bytes());
    Some(reply)
}

/// Blank out everything from the config, and anything shaped like an address.
fn scrub(line: &str, redact: &[String]) -> String {
    let mut line = line.to_owned();
    for secret in redact.iter().filter(|s| !s.is_empty()) {
        line = line.replace(secret.as_str(), "<redacted>");
    }
    line.split(' ')
        .map(|word| {
            let bare =
                word.trim_matches(|c: char| !c.is_ascii_alphanumeric() && c != ':' && c != '.');
            if bare.parse::<SocketAddr>().is_ok() || bare.parse::<IpAddr>().is_ok() {
                "<addr>"
            } else {
                word
            }
        })
        .collect::<Vec<_>>()
        .join(" ")
}

/// With `OXTUN_LIVE_LOG` set: the engine's own account of a period, scrubbed.
fn print_engine_log_since(since: Instant, redact: &[String]) {
    if std::env::var_os(LOG_VAR).is_none() {
        return;
    }
    for (at, level, line) in captured_logs_timed() {
        // Span bookkeeping and per-task chatter say nothing about the protocol.
        if at < since || line.contains("gotatun::task") {
            continue;
        }
        let offset = at.duration_since(since).as_secs_f64();
        println!("  +{offset:6.1}s [{level}] {}", scrub(&line, redact));
    }
}

/// Engine warnings and errors, with everything from the config blanked out.
fn print_engine_warnings(redact: &[String]) {
    let logs = captured_logs();
    let mut shown = 0;
    for (level, line) in logs.iter().filter(|(level, _)| *level <= 1) {
        if shown < 20 {
            println!("  engine log [{level}] {}", scrub(line, redact));
        }
        shown += 1;
    }
    println!(
        "engine log: {} lines captured, {shown} at warn or error level",
        logs.len()
    );
}

#[test]
#[ignore = "talks to a real WireGuard server; needs OXTUN_LIVE_CONF"]
fn live_tunnel() {
    let Ok(path) = std::env::var(CONF_VAR) else {
        println!("{CONF_VAR} is not set; skipping the live test");
        return;
    };
    if std::env::var_os(REFERENCE_VAR).is_some() {
        // One identity, one client at a time.
        println!("{REFERENCE_VAR} is set; leaving the server to the reference client");
        return;
    }
    let text =
        std::fs::read_to_string(&path).expect("cannot read the file named by OXTUN_LIVE_CONF");
    let mut conf = parse_wg_quick(&text).unwrap_or_else(|e| panic!("config: {e}"));
    if let Some(secs) = std::env::var(KEEPALIVE_VAR)
        .ok()
        .and_then(|v| v.parse::<u16>().ok())
    {
        conf.keepalive = Some(secs).filter(|&s| s != 0);
    }
    let flag = |name: &str| std::env::var_os(name).is_some();
    let (quick, echo, active) = (flag(QUICK_VAR), flag(ECHO_VAR), flag(ACTIVE_VAR));
    drop(text);

    // --- 1. resolve ---------------------------------------------------------
    let resolved: Vec<SocketAddr> = (conf.endpoint_host.as_str(), conf.endpoint_port)
        .to_socket_addrs()
        .map(Iterator::collect)
        .unwrap_or_default();
    assert!(!resolved.is_empty(), "the endpoint host did not resolve");
    let endpoint = *resolved
        .iter()
        .find(|a| a.is_ipv4())
        .unwrap_or(&resolved[0]);
    println!(
        "config parsed: 1 peer, {} allowed network(s), keepalive {:?}, preshared key {}; \
         endpoint resolved to {} address(es), using IPv{}",
        conf.allowed_ips.len(),
        conf.keepalive,
        if conf.preshared_key.is_some() {
            "yes"
        } else {
            "no"
        },
        resolved.len(),
        if endpoint.is_ipv4() { 4 } else { 6 },
    );
    // The engine cannot show keepalives it receives, so optionally watch the wire.
    let server = endpoint;
    let wiretap = flag(WIRETAP_VAR).then(|| Wiretap::start(server));
    let endpoint = wiretap.as_ref().map_or(endpoint, |tap| tap.address);
    let target = conf.ping_target().unwrap_or_else(|e| panic!("{e}"));
    let redact = vec![
        server.to_string(),
        conf.private_key.clone(),
        conf.public_key.clone(),
        conf.preshared_key.clone().unwrap_or_default(),
        conf.endpoint_host.clone(),
        endpoint.to_string(),
        endpoint.ip().to_string(),
        conf.address.to_string(),
        target.to_string(),
    ];
    let engine_config = conf.engine_config(endpoint);

    // --- 2. start and first handshake -----------------------------------------
    let started = Instant::now();
    let tunnel = Tunnel::try_start(&engine_config).unwrap_or_else(|e| panic!("oxtun_start: {e}"));
    let mut live = Live {
        tunnel,
        source: conf.address,
        target,
        sequence: 0,
    };
    if let Ok(interface) = std::env::var(BIND_VAR) {
        println!(
            "UDP socket bound to {interface}: transport_up {}",
            live.tunnel.stats()["transport_up"]
        );
    }
    match live.wait_for_handshake(HANDSHAKE_TIMEOUT) {
        Some(_) => println!(
            "handshake: completed {:.0} ms after oxtun_start",
            started.elapsed().as_secs_f64() * 1000.0
        ),
        None => {
            let (rx, tx) = live.counters();
            println!(
                "handshake: none within {HANDSHAKE_TIMEOUT:?}. Sent {tx} bytes of handshake \
                 initiations ({} attempts), received {rx} bytes. {}",
                tx / 148,
                if rx == 0 {
                    "Nothing came back at all: a local firewall blocking this test binary's \
                     outbound UDP, a wrong endpoint, or the server being down."
                } else {
                    "Something came back but no handshake completed: check the keys."
                }
            );
            print_engine_warnings(&redact);
            panic!("no handshake with the real server");
        }
    }

    // --- 3. ping ----------------------------------------------------------------
    let series = live.ping_series(20, 56, Duration::from_millis(250));
    println!("ping: {}", series.describe());
    if series.rtts.is_empty() {
        let (rx, tx) = live.counters();
        print_engine_warnings(&redact);
        panic!(
            "handshake succeeded but no echo reply came back (rx {rx} B, tx {tx} B); \
             the default target may not answer pings, try {PING_VAR}"
        );
    }
    assert!(
        series.rtts.len() >= 15,
        "more than a quarter of the pings were lost"
    );

    if !quick {
        // --- 4. reconfigure with the identical document ------------------------------
        let age_before = live.handshake_age();
        let (rx_before, tx_before) = live.counters();
        live.tunnel
            .reconfigure(&engine_config)
            .unwrap_or_else(|e| panic!("oxtun_reconfigure: {e}"));
        let age_after = live.handshake_age();
        let (rx_after, tx_after) = live.counters();
        assert!(
            age_after.is_some(),
            "an identical reconfigure dropped the session"
        );
        assert!(
            age_after >= age_before,
            "an identical reconfigure caused a new handshake"
        );
        assert!(
            rx_after >= rx_before && tx_after >= tx_before,
            "counters were reset"
        );
        let first = live.ping(56, PING_TIMEOUT);
        println!(
            "reconfigure (identical): session kept (handshake age {age_before:?} -> {age_after:?} s), \
         next ping {}",
            first.map_or("LOST".to_owned(), |d| format!(
                "{:.1} ms",
                d.as_secs_f64() * 1000.0
            ))
        );
        assert!(
            first.is_some(),
            "traffic did not continue on the kept session"
        );

        // --- 5. rebind ------------------------------------------------------------------
        let port_before = live.tunnel.listen_port();
        assert_eq!(live.tunnel.rebind(), 0, "oxtun_rebind failed");
        let rehandshake = live.wait_for_handshake(HANDSHAKE_TIMEOUT);
        println!(
            "rebind: local port {}, new handshake after {}",
            if live.tunnel.listen_port() == port_before {
                "kept"
            } else {
                "changed"
            },
            rehandshake.map_or("TIMEOUT".to_owned(), |d| format!(
                "{:.0} ms",
                d.as_secs_f64() * 1000.0
            ))
        );
        assert!(rehandshake.is_some(), "no handshake after rebind");
        live.expect_traffic("rebind");

        // --- 6. suspend and resume --------------------------------------------------------
        assert_eq!(live.tunnel.suspend(), 0, "oxtun_suspend failed");
        let while_suspended = live.ping(56, Duration::from_secs(1));
        assert!(
            while_suspended.is_none(),
            "a ping was answered while suspended"
        );
        std::thread::sleep(Duration::from_secs(4));
        live.tunnel.utun.drain();
        assert_eq!(live.tunnel.resume(), 0, "oxtun_resume failed");
        let rehandshake = live.wait_for_handshake(HANDSHAKE_TIMEOUT);
        println!(
            "suspend 5 s (no traffic while suspended), resume: new handshake after {}",
            rehandshake.map_or("TIMEOUT".to_owned(), |d| format!(
                "{:.0} ms",
                d.as_secs_f64() * 1000.0
            ))
        );
        assert!(rehandshake.is_some(), "no handshake after resume");
        live.expect_traffic("resume");
    }

    // --- 7. idle: keepalives hold the session ---------------------------------------------
    let idle_secs: u64 = std::env::var(IDLE_VAR)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(150);
    if idle_secs > 0 {
        let (rx_start, tx_start) = live.counters();
        let idle_started = Instant::now();
        let mut ages = Vec::new();
        let mut rekeys = 0;
        let mut inbound = 0;
        let mut answered = 0;
        let mut counters = (rx_start, tx_start);
        let mut last_age_sample = Instant::now();
        let mut last_ping = Instant::now();
        let verbose = flag(LOG_VAR);
        live.tunnel.utun.drain();
        while idle_started.elapsed() < Duration::from_secs(idle_secs) {
            // Whatever the remote side sends into the tunnel on its own.
            if let Some(packet) = live.tunnel.utun.recv(Duration::from_millis(200)) {
                let offset = idle_started.elapsed().as_secs_f64();
                let ours = packet.len() >= 28
                    && packet[9] == 1
                    && packet[20] == 0
                    && packet[24..26] == PING_ID.to_be_bytes();
                if !ours {
                    inbound += 1;
                    if verbose {
                        println!(
                            "  +{offset:6.1}s inbound packet: {}",
                            describe_packet(&packet, live.source)
                        );
                    }
                    if echo && let Some(reply) = echo_reply_for(&packet, live.source) {
                        live.tunnel.utun.send(&reply);
                        answered += 1;
                    }
                }
            }
            let now = live.counters();
            if verbose && now != counters {
                println!(
                    "  +{:6.1}s wire: rx +{} B, tx +{} B",
                    idle_started.elapsed().as_secs_f64(),
                    now.0 - counters.0,
                    now.1 - counters.1
                );
            }
            counters = now;
            if active && last_ping.elapsed() >= Duration::from_secs(2) {
                last_ping = Instant::now();
                live.sequence = live.sequence.wrapping_add(1);
                let body = payload(live.sequence.into(), 56);
                live.tunnel.utun.send(&icmp_echo_request(
                    live.source,
                    live.target,
                    PING_ID,
                    live.sequence,
                    &body,
                ));
            }
            if last_age_sample.elapsed() >= Duration::from_secs(1) {
                last_age_sample = Instant::now();
                let age = live.handshake_age();
                if let (Some(previous), Some(now)) = (ages.last().copied().flatten(), age)
                    && now < previous
                {
                    rekeys += 1;
                }
                ages.push(age);
            }
        }
        let (rx_end, tx_end) = live.counters();
        let oldest = ages.iter().flatten().max().copied();
        let gaps = ages.iter().filter(|age| age.is_none()).count();
        println!(
            "idle {idle_secs} s ({}; keepalive {:?}; echo responder {}): handshake age sampled \
             every second, oldest {oldest:?} s, {gaps} sample(s) without a session, \
             {rekeys} new handshake(s); {inbound} unsolicited inbound packet(s), {answered} answered; \
             engine sent {} B and received {} B meanwhile",
            if active {
                "pinging every 2 s"
            } else {
                "no tunnel traffic from us"
            },
            conf.keepalive,
            if echo { "on" } else { "off" },
            tx_end - tx_start,
            rx_end - rx_start
        );
        assert_eq!(gaps, 0, "the session was lost while idle");
        assert!(
            oldest.unwrap_or(u64::MAX) < 180,
            "the handshake went stale while idle"
        );
        if conf.keepalive.is_some() {
            assert!(tx_end > tx_start, "no keepalives were sent while idle");
        }
        if let Some(tap) = &wiretap {
            tap.print_since(idle_started);
        }
        print_engine_log_since(idle_started, &redact);
        live.tunnel.utun.drain();
        let first = live.ping(56, PING_TIMEOUT);
        println!(
            "after idle: first ping {}",
            first.map_or("LOST".to_owned(), |d| format!(
                "{:.1} ms",
                d.as_secs_f64() * 1000.0
            ))
        );
        live.expect_traffic("after idle");
    } else {
        println!("idle check skipped ({IDLE_VAR}=0)");
    }

    // --- 8. a small paced burst of full-size packets ------------------------------------------
    // About 140 kB each way at roughly 1 Mbit/s: a sanity check that large
    // packets survive, not a throughput measurement.
    let burst_ok = if quick {
        true
    } else {
        let size = usize::from(conf.mtu.min(1420)) - 28 - 20;
        let burst_started = Instant::now();
        let burst = live.ping_series(100, size, Duration::from_millis(10));
        let seconds = burst_started.elapsed().as_secs_f64();
        let bytes = burst.rtts.len() * (size + 28);
        println!(
            "paced burst of {}-byte packets: {}; {:.0} kB echoed in {seconds:.1} s \
         ({:.2} Mbit/s each way, limited by pacing)",
            size + 28,
            burst.describe(),
            bytes as f64 / 1000.0,
            bytes as f64 * 8.0 / seconds / 1e6
        );
        burst.rtts.len() >= 90
    };

    // --- 9. stop ----------------------------------------------------------------------------------
    let (rx, tx) = live.counters();
    let stop_started = Instant::now();
    live.tunnel.stop();
    println!(
        "stop: {:.0} ms; totals rx {rx} B, tx {tx} B; session lasted {:.0} s",
        stop_started.elapsed().as_secs_f64() * 1000.0,
        started.elapsed().as_secs_f64()
    );
    assert!(oxtun_engine::oxtun_stats_json(live.tunnel.handle).is_null());
    print_engine_warnings(&redact);
    assert!(burst_ok, "the paced burst lost more than 10%");
}

#[test]
fn wg_quick_parser_reads_the_fields_the_engine_needs() {
    // Documentation addresses and all-zero/ones keys; not a real config.
    let text = "\
# comment
[Interface]
PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
Address = 192.0.2.7/32, 2001:db8::7/128
DNS = 192.0.2.1
MTU = 1380

[Peer]
PublicKey = //////////////////////////////////////////8=
Endpoint = vpn.example.com:51820   # trailing comment
AllowedIPs = 198.51.100.0/24, 203.0.113.0/25
PersistentKeepalive = 25

[Peer]
PublicKey = ignored
";
    let conf = parse_wg_quick(text).unwrap();
    assert_eq!(conf.address, Ipv4Addr::new(192, 0, 2, 7));
    assert_eq!(conf.mtu, 1380);
    assert_eq!(
        (conf.endpoint_host.as_str(), conf.endpoint_port),
        ("vpn.example.com", 51820)
    );
    assert_eq!(conf.allowed_ips, ["198.51.100.0/24", "203.0.113.0/25"]);
    assert_eq!(conf.keepalive, Some(25));
    assert!(conf.preshared_key.is_none());
    assert!(conf.public_key.starts_with("////"));
    assert_eq!(conf.ping_target().unwrap(), Ipv4Addr::new(198, 51, 100, 1));

    let document = conf.engine_config(SocketAddr::new(
        IpAddr::V4(Ipv4Addr::new(192, 0, 2, 9)),
        51820,
    ));
    assert_eq!(document["peers"][0]["endpoint"], "192.0.2.9:51820");
    assert_eq!(document["peers"][0]["persistent_keepalive"], 25);
    assert_eq!(document["mtu"], 1380);

    assert_eq!(
        parse_wg_quick("[Interface]\n").err().unwrap(),
        "no Endpoint in [Peer]"
    );
}

#[test]
fn echo_responder_answers_only_requests_to_its_own_address() {
    let ours = Ipv4Addr::new(192, 0, 2, 7);
    let peer = Ipv4Addr::new(198, 51, 100, 1);
    let request = icmp_echo_request(peer, ours, 9, 3, &payload(1, 40));
    let reply = echo_reply_for(&request, ours).expect("a reply");
    assert!(checksum_is_valid(&reply[..20]) && checksum_is_valid(&reply[20..]));
    assert_eq!(reply[20], 0);
    assert_eq!(
        (&reply[12..16], &reply[16..20]),
        (&ours.octets()[..], &peer.octets()[..])
    );
    assert_eq!(reply[24..], request[24..]);
    assert!(echo_reply_for(&reply, ours).is_none(), "answered a reply");
    let elsewhere = icmp_echo_request(peer, Ipv4Addr::new(192, 0, 2, 8), 9, 3, &[]);
    assert!(echo_reply_for(&elsewhere, ours).is_none());

    let described = describe_packet(&request, ours);
    assert_eq!(described, "68 bytes, ICMP type 8 code 0, to our address");
    assert!(!describe_packet(&udp_v4(peer, ours, &[0; 8]), ours).contains('.'));
}

/// The same idle period without the engine: the test suite's independent
/// WireGuard endpoint (tests/reference) dials the server, confirms the
/// session with one keepalive and then only listens, answering handshakes.
/// Shows which idle behaviour belongs to the server rather than to GotaTun.
#[test]
#[ignore = "talks to a real WireGuard server; needs OXTUN_LIVE_CONF and OXTUN_LIVE_REFERENCE"]
fn live_idle_with_independent_client() {
    let (Ok(path), true) = (
        std::env::var(CONF_VAR),
        std::env::var_os(REFERENCE_VAR).is_some(),
    ) else {
        println!("{CONF_VAR} and {REFERENCE_VAR} are not both set; skipping");
        return;
    };
    let text =
        std::fs::read_to_string(&path).expect("cannot read the file named by OXTUN_LIVE_CONF");
    let conf = parse_wg_quick(&text).unwrap_or_else(|e| panic!("config: {e}"));
    drop(text);
    let server = (conf.endpoint_host.as_str(), conf.endpoint_port)
        .to_socket_addrs()
        .ok()
        .and_then(|mut found| found.find(SocketAddr::is_ipv4))
        .expect("the endpoint host did not resolve to an IPv4 address");
    let idle_secs: u64 = std::env::var(IDLE_VAR)
        .ok()
        .and_then(|v| v.parse().ok())
        .unwrap_or(35);

    let keys = Keys::from_private(&conf.private_key);
    let mut client = reference::Reference::bound(
        "0.0.0.0:0",
        &keys,
        &conf.public_key,
        conf.preshared_key.as_deref(),
    );
    let started = Instant::now();
    client.initiate_handshake_with(server);
    client.send_packet(&[]);
    println!(
        "independent client: handshake completed in {:.0} ms, keepalive sent; now silent",
        started.elapsed().as_secs_f64() * 1000.0
    );

    let idle_started = Instant::now();
    let mut initiations = 0;
    while idle_started.elapsed() < Duration::from_secs(idle_secs) {
        let Some((message, from)) = client.poll() else {
            continue;
        };
        if from != server {
            continue;
        }
        let offset = idle_started.elapsed().as_secs_f64();
        match message.first() {
            Some(&reference::INITIATION) => {
                initiations += 1;
                client.answer_initiation(&message, from);
                println!("  +{offset:6.2}s server -> us: handshake initiation; answered");
            }
            Some(&reference::DATA) => match client.open_data(&message) {
                Some(0) => println!("  +{offset:6.2}s server -> us: keepalive, authentic"),
                Some(n) => println!("  +{offset:6.2}s server -> us: data, {n} B, authentic"),
                None => println!(
                    "  +{offset:6.2}s server -> us: data message that does not authenticate ({} B)",
                    message.len()
                ),
            },
            _ => println!(
                "  +{offset:6.2}s server -> us: other message ({} B)",
                message.len()
            ),
        }
    }
    println!(
        "independent client: {initiations} handshake(s) initiated by the server in {idle_secs} s \
         during which we sent nothing but handshake responses"
    );
}
