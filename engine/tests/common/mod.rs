// SPDX-License-Identifier: MIT

//! Shared harness: engines driven through the C ABI, each with a datagram
//! socketpair standing in for its utun.

#![allow(dead_code)]

use std::ffi::{CStr, CString, c_char, c_void};
use std::io::ErrorKind;
use std::net::{Ipv4Addr, Ipv6Addr};
use std::os::fd::AsRawFd;
use std::os::unix::net::UnixDatagram;
use std::ptr;
use std::sync::{Mutex, Once};
use std::time::{Duration, Instant};

use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use gotatun::x25519::{PublicKey, StaticSecret};
use oxtun_engine::*;
use serde_json::{Value, json};

/// Handshake retries run on a 5 second timer, so waits must outlast one.
pub const PATIENCE: Duration = Duration::from_secs(20);

const AF_INET_HEADER: [u8; 4] = [0, 0, 0, 2];
const AF_INET6_HEADER: [u8; 4] = [0, 0, 0, 30];

// --- keys -------------------------------------------------------------------

/// A throwaway key pair, base64 encoded as in the JSON documents.
#[derive(Clone)]
pub struct Keys {
    pub private: String,
    pub public: String,
}

impl Keys {
    /// The pair for an existing base64 private key.
    pub fn from_private(private: &str) -> Self {
        let bytes: [u8; 32] = BASE64
            .decode(private)
            .ok()
            .and_then(|b| b.try_into().ok())
            .expect("not a base64 X25519 private key");
        let secret = StaticSecret::from(bytes);
        remember_secret(private);
        Self {
            public: BASE64.encode(PublicKey::from(&secret).as_bytes()),
            private: private.to_owned(),
        }
    }

    pub fn generate() -> Self {
        let secret = StaticSecret::random();
        let keys = Self {
            public: BASE64.encode(PublicKey::from(&secret).as_bytes()),
            private: BASE64.encode(secret.to_bytes()),
        };
        remember_secret(&keys.private);
        keys
    }
}

pub fn preshared_key() -> String {
    let key = BASE64.encode(StaticSecret::random().to_bytes());
    remember_secret(&key);
    key
}

// --- log capture --------------------------------------------------------------

static LOG: Mutex<Vec<(Instant, i32, String)>> = Mutex::new(Vec::new());
static SECRETS: Mutex<Vec<String>> = Mutex::new(Vec::new());
static LOGGER: Once = Once::new();

unsafe extern "C" fn capture(_context: *mut c_void, level: i32, message: *const c_char) {
    let message = unsafe { CStr::from_ptr(message) }
        .to_string_lossy()
        .into_owned();
    LOG.lock().unwrap().push((Instant::now(), level, message));
}

/// Route engine logs (at trace level) into an in-memory buffer.
pub fn capture_logs() {
    LOGGER.call_once(|| unsafe { oxtun_set_logger(Some(capture), ptr::null_mut(), 4) });
}

pub fn captured_logs() -> Vec<(i32, String)> {
    captured_logs_timed()
        .into_iter()
        .map(|(_, level, line)| (level, line))
        .collect()
}

/// As `captured_logs`, with the time each line was logged.
pub fn captured_logs_timed() -> Vec<(Instant, i32, String)> {
    LOG.lock().unwrap().clone()
}

fn remember_secret(secret: &str) {
    SECRETS.lock().unwrap().push(secret.to_owned());
}

/// Every private and preshared key any test in this process generated.
pub fn known_secrets() -> Vec<String> {
    SECRETS.lock().unwrap().clone()
}

// --- fake utun ------------------------------------------------------------------

/// The test's end of a socketpair whose other end is an engine's "utun".
pub struct FakeUtun {
    socket: UnixDatagram,
}

impl FakeUtun {
    /// Returns the test end and the end to hand to `oxtun_start`.
    pub fn pair() -> (Self, UnixDatagram) {
        let (ours, theirs) = UnixDatagram::pair().unwrap();
        // macOS defaults (2 KiB datagrams, 4 KiB receive queue) hold barely
        // two packets.
        for socket in [&ours, &theirs] {
            set_buffer(socket, libc::SO_SNDBUF, 1 << 20);
            set_buffer(socket, libc::SO_RCVBUF, 4 << 20);
        }
        (Self { socket: ours }, theirs)
    }

    /// Write one IP packet as a utun frame. Returns false if the queue is full.
    pub fn try_send(&self, packet: &[u8]) -> bool {
        let header = match packet[0] >> 4 {
            6 => AF_INET6_HEADER,
            _ => AF_INET_HEADER,
        };
        self.try_send_raw(&[&header[..], packet].concat())
    }

    pub fn try_send_raw(&self, frame: &[u8]) -> bool {
        match self.socket.send(frame) {
            Ok(_) => true,
            Err(e) if e.raw_os_error() == Some(libc::ENOBUFS) => false,
            Err(e) if e.kind() == ErrorKind::WouldBlock => false,
            Err(e) => panic!("fake utun write failed: {e}"),
        }
    }

    pub fn send(&self, packet: &[u8]) {
        let deadline = Instant::now() + Duration::from_secs(5);
        while !self.try_send(packet) {
            assert!(Instant::now() < deadline, "fake utun stayed full");
            std::thread::sleep(Duration::from_millis(1));
        }
    }

    /// The raw result of a write, for asserting that the engine's end closed.
    pub fn send_result(&self, packet: &[u8]) -> std::io::Result<usize> {
        self.socket.send(&[&AF_INET_HEADER[..], packet].concat())
    }

    /// Read one utun frame and return `(af_header, ip_packet)`.
    pub fn recv_frame(&self, timeout: Duration) -> Option<([u8; 4], Vec<u8>)> {
        self.socket.set_read_timeout(Some(timeout)).unwrap();
        let mut buf = vec![0u8; 8192];
        match self.socket.recv(&mut buf) {
            Ok(n) if n >= 4 => Some((buf[..4].try_into().unwrap(), buf[4..n].to_vec())),
            Ok(_) => None,
            Err(e) if matches!(e.kind(), ErrorKind::WouldBlock | ErrorKind::TimedOut) => None,
            Err(e) => panic!("fake utun read failed: {e}"),
        }
    }

    pub fn recv(&self, timeout: Duration) -> Option<Vec<u8>> {
        self.recv_frame(timeout).map(|(_, packet)| packet)
    }

    /// Discard anything queued.
    pub fn drain(&self) {
        while self.recv(Duration::from_millis(50)).is_some() {}
    }
}

fn set_buffer(socket: &UnixDatagram, option: libc::c_int, bytes: libc::c_int) {
    // Best effort: a smaller buffer only makes the harness retry more.
    unsafe {
        libc::setsockopt(
            socket.as_raw_fd(),
            libc::SOL_SOCKET,
            option,
            (&raw const bytes).cast(),
            size_of::<libc::c_int>() as libc::socklen_t,
        );
    }
}

// --- engine handle ---------------------------------------------------------------

/// One engine, started and driven only through the exported C functions.
pub struct Tunnel {
    pub handle: *mut OxtunEngine,
    pub utun: FakeUtun,
}

// The header promises that a handle may be used from any thread.
unsafe impl Send for Tunnel {}
unsafe impl Sync for Tunnel {}

fn take_string(string: *mut c_char) -> Option<String> {
    if string.is_null() {
        return None;
    }
    let text = unsafe { CStr::from_ptr(string) }
        .to_str()
        .unwrap()
        .to_owned();
    unsafe { oxtun_string_free(string) };
    Some(text)
}

impl Tunnel {
    pub fn start(config: &Value) -> Self {
        Self::try_start(config).expect("oxtun_start failed")
    }

    pub fn try_start(config: &Value) -> Result<Self, String> {
        capture_logs();
        let (utun, engine_end) = FakeUtun::pair();
        let config = CString::new(config.to_string()).unwrap();
        let mut error = ptr::null_mut();
        let handle = unsafe { oxtun_start(config.as_ptr(), engine_end.as_raw_fd(), &mut error) };
        // The engine works on its own duplicate; the caller's fd may go away.
        drop(engine_end);
        if handle.is_null() {
            return Err(take_string(error).expect("NULL handle without an error message"));
        }
        assert!(error.is_null(), "error set on success");
        Ok(Self { handle, utun })
    }

    /// Applied in full, or refused.
    pub fn reconfigure(&self, config: &Value) -> Result<(), String> {
        match self.reconfigure_status(config) {
            (0, None) => Ok(()),
            (-1, Some(error)) => Err(error),
            other => panic!("unexpected outcome {other:?}"),
        }
    }

    /// Taken but not in full effect: why.
    pub fn reconfigure_incomplete(&self, config: &Value) -> String {
        match self.reconfigure_status(config) {
            (1, Some(why)) => why,
            other => panic!("unexpected outcome {other:?}"),
        }
    }

    fn reconfigure_status(&self, config: &Value) -> (i32, Option<String>) {
        let config = CString::new(config.to_string()).unwrap();
        let mut error = ptr::null_mut();
        let status = unsafe { oxtun_reconfigure(self.handle, config.as_ptr(), &mut error) };
        (status, take_string(error))
    }

    pub fn stats(&self) -> Value {
        let text = take_string(oxtun_stats_json(self.handle)).expect("stats were NULL");
        serde_json::from_str(&text).expect("stats are not JSON")
    }

    pub fn listen_port(&self) -> u16 {
        self.stats()["listen_port"].as_u64().unwrap() as u16
    }

    /// Stats of the peer with this public key.
    pub fn peer(&self, public_key: &str) -> Value {
        self.stats()["peers"]
            .as_array()
            .unwrap()
            .iter()
            .find(|peer| peer["public_key"] == public_key)
            .cloned()
            .unwrap_or_else(|| panic!("no peer {public_key} in stats"))
    }

    /// Age of the current session's handshake; `None` without a session.
    pub fn handshake_age(&self, public_key: &str) -> Option<u64> {
        let peer = self.peer(public_key);
        peer["has_session"]
            .as_bool()
            .unwrap()
            .then(|| peer["last_handshake_age_secs"].as_u64())
            .flatten()
    }

    pub fn wait_for_handshake(&self, public_key: &str) {
        wait_until("a handshake", || self.handshake_age(public_key).is_some());
    }

    pub fn rebind(&self) -> i32 {
        oxtun_rebind(self.handle)
    }

    pub fn suspend(&self) -> i32 {
        oxtun_suspend(self.handle)
    }

    pub fn resume(&self) -> i32 {
        oxtun_resume(self.handle)
    }

    pub fn stop(&mut self) {
        oxtun_stop(self.handle);
    }
}

impl Drop for Tunnel {
    fn drop(&mut self) {
        // Stopping twice is harmless: the handle is simply unknown by then.
        oxtun_stop(self.handle);
    }
}

pub fn wait_until(what: &str, mut condition: impl FnMut() -> bool) {
    let deadline = Instant::now() + PATIENCE;
    while !condition() {
        assert!(Instant::now() < deadline, "timed out waiting for {what}");
        std::thread::sleep(Duration::from_millis(20));
    }
}

/// Send `packet` into `from` until the identical packet leaves `to`.
///
/// Resending covers packets dropped while a handshake is still in flight.
pub fn deliver(from: &Tunnel, to: &Tunnel, packet: &[u8]) {
    let deadline = Instant::now() + PATIENCE;
    loop {
        from.utun.send(packet);
        let attempt = Instant::now() + Duration::from_millis(300);
        while let Some(remaining) = attempt.checked_duration_since(Instant::now()) {
            match to.utun.recv_frame(remaining) {
                Some((header, received)) if received == packet => {
                    let expected = match packet[0] >> 4 {
                        6 => AF_INET6_HEADER,
                        _ => AF_INET_HEADER,
                    };
                    assert_eq!(header, expected, "wrong utun address family header");
                    return;
                }
                // An earlier resend or unrelated traffic.
                Some(_) => continue,
                None => break,
            }
        }
        if Instant::now() >= deadline {
            // Everything needed to tell a lost handshake from a dead utun.
            eprintln!("sender: {}\nreceiver: {}", from.stats(), to.stats());
            let logs = captured_logs();
            for (level, line) in logs.iter().skip(logs.len().saturating_sub(400)) {
                eprintln!("[{level}] {line}");
            }
            panic!("packet was not delivered through the tunnel");
        }
    }
}

/// Assert that `packet` written into `from` does not come out of `to`.
pub fn assert_not_delivered(from: &Tunnel, to: &Tunnel, packet: &[u8]) {
    to.utun.drain();
    for _ in 0..3 {
        from.utun.send(packet);
    }
    let deadline = Instant::now() + Duration::from_millis(700);
    while let Some(remaining) = deadline.checked_duration_since(Instant::now()) {
        if let Some(received) = to.utun.recv(remaining) {
            assert_ne!(
                received, packet,
                "packet crossed a tunnel that should be down"
            );
        }
    }
}

/// A UDP port on localhost that was free a moment ago.
pub fn free_port() -> u16 {
    std::net::UdpSocket::bind("[::]:0")
        .unwrap()
        .local_addr()
        .unwrap()
        .port()
}

// --- config documents ---------------------------------------------------------------

pub fn peer(public_key: &str, endpoint_port: Option<u16>, allowed_ips: &[&str]) -> Value {
    let mut peer = json!({ "public_key": public_key, "allowed_ips": allowed_ips });
    if let Some(port) = endpoint_port {
        peer["endpoint"] = json!(format!("127.0.0.1:{port}"));
    }
    peer
}

pub fn config(keys: &Keys, listen_port: u16, peers: Vec<Value>) -> Value {
    json!({
        "private_key": keys.private,
        "listen_port": listen_port,
        "mtu": 1420,
        "peers": peers,
    })
}

pub const A_V4: Ipv4Addr = Ipv4Addr::new(10, 99, 0, 1);
pub const B_V4: Ipv4Addr = Ipv4Addr::new(10, 99, 0, 2);
pub const C_V4: Ipv4Addr = Ipv4Addr::new(10, 99, 0, 3);
pub const A_V6: Ipv6Addr = Ipv6Addr::new(0xfd99, 0, 0, 0, 0, 0, 0, 1);
pub const B_V6: Ipv6Addr = Ipv6Addr::new(0xfd99, 0, 0, 0, 0, 0, 0, 2);

pub const A_IPS: &[&str] = &["10.99.0.1/32", "fd99::1/128"];
pub const B_IPS: &[&str] = &["10.99.0.2/32", "fd99::2/128"];
pub const C_IPS: &[&str] = &["10.99.0.3/32"];

/// Two connected engines: A dials B on loopback, B learns A's endpoint.
pub struct Pair {
    pub a: Tunnel,
    pub b: Tunnel,
    pub a_keys: Keys,
    pub b_keys: Keys,
}

impl Pair {
    pub fn start() -> Self {
        let a_keys = Keys::generate();
        let b_keys = Keys::generate();
        let b = Tunnel::start(&config(&b_keys, 0, vec![peer(&a_keys.public, None, A_IPS)]));
        let a = Tunnel::start(&config(
            &a_keys,
            0,
            vec![peer(&b_keys.public, Some(b.listen_port()), B_IPS)],
        ));
        Self {
            a,
            b,
            a_keys,
            b_keys,
        }
    }

    pub fn a_config(&self, peers: Vec<Value>) -> Value {
        config(&self.a_keys, 0, peers)
    }

    /// A's entry for B as started.
    pub fn b_as_peer(&self) -> Value {
        peer(&self.b_keys.public, Some(self.b.listen_port()), B_IPS)
    }
}

// --- packets ------------------------------------------------------------------------

fn checksum(parts: &[&[u8]]) -> u16 {
    let mut sum = 0u32;
    for part in parts {
        for pair in part.chunks(2) {
            let word = u16::from_be_bytes([pair[0], *pair.get(1).unwrap_or(&0)]);
            sum += u32::from(word);
        }
    }
    while sum >> 16 != 0 {
        sum = (sum & 0xffff) + (sum >> 16);
    }
    !(sum as u16)
}

fn ipv4(source: Ipv4Addr, destination: Ipv4Addr, protocol: u8, payload: &[u8]) -> Vec<u8> {
    let total = 20 + payload.len();
    let mut packet = vec![0u8; 20];
    packet[0] = 0x45;
    packet[2..4].copy_from_slice(&(total as u16).to_be_bytes());
    packet[4..6].copy_from_slice(&0x1234u16.to_be_bytes());
    packet[6] = 0x40; // don't fragment
    packet[8] = 64;
    packet[9] = protocol;
    packet[12..16].copy_from_slice(&source.octets());
    packet[16..20].copy_from_slice(&destination.octets());
    let sum = checksum(&[&packet]);
    packet[10..12].copy_from_slice(&sum.to_be_bytes());
    packet.extend_from_slice(payload);
    packet
}

fn udp_header(source_port: u16, destination_port: u16, payload: &[u8]) -> Vec<u8> {
    let mut udp = Vec::with_capacity(8 + payload.len());
    udp.extend_from_slice(&source_port.to_be_bytes());
    udp.extend_from_slice(&destination_port.to_be_bytes());
    udp.extend_from_slice(&((8 + payload.len()) as u16).to_be_bytes());
    udp.extend_from_slice(&[0, 0]);
    udp.extend_from_slice(payload);
    udp
}

/// A complete IPv4 UDP packet with valid checksums.
pub fn udp_v4(source: Ipv4Addr, destination: Ipv4Addr, payload: &[u8]) -> Vec<u8> {
    let mut udp = udp_header(40000, 7, payload);
    let length = (udp.len() as u16).to_be_bytes();
    let pseudo = [
        &source.octets()[..],
        &destination.octets()[..],
        &[0, 17],
        &length[..],
    ]
    .concat();
    let sum = checksum(&[&pseudo, &udp]);
    udp[6..8].copy_from_slice(&sum.to_be_bytes());
    ipv4(source, destination, 17, &udp)
}

/// A complete IPv6 UDP packet with a valid checksum.
pub fn udp_v6(source: Ipv6Addr, destination: Ipv6Addr, payload: &[u8]) -> Vec<u8> {
    let mut udp = udp_header(40000, 7, payload);
    let length = (udp.len() as u32).to_be_bytes();
    let pseudo = [
        &source.octets()[..],
        &destination.octets()[..],
        &length[..],
        &[0, 0, 0, 17],
    ]
    .concat();
    let sum = checksum(&[&pseudo, &udp]);
    udp[6..8].copy_from_slice(&sum.to_be_bytes());

    let mut packet = vec![0u8; 40];
    packet[0] = 0x60;
    packet[4..6].copy_from_slice(&(udp.len() as u16).to_be_bytes());
    packet[6] = 17;
    packet[7] = 64;
    packet[8..24].copy_from_slice(&source.octets());
    packet[24..40].copy_from_slice(&destination.octets());
    packet.extend_from_slice(&udp);
    packet
}

/// An ICMP echo request with valid checksums.
pub fn icmp_echo_request(
    source: Ipv4Addr,
    destination: Ipv4Addr,
    identifier: u16,
    sequence: u16,
    payload: &[u8],
) -> Vec<u8> {
    let mut icmp = vec![8, 0, 0, 0];
    icmp.extend_from_slice(&identifier.to_be_bytes());
    icmp.extend_from_slice(&sequence.to_be_bytes());
    icmp.extend_from_slice(payload);
    let sum = checksum(&[&icmp]);
    icmp[2..4].copy_from_slice(&sum.to_be_bytes());
    ipv4(source, destination, 1, &icmp)
}

/// Whether `data` (an IPv4 header or a whole ICMP message) sums to zero.
pub fn checksum_is_valid(data: &[u8]) -> bool {
    checksum(&[data]) == 0
}

/// A payload of `len` bytes that differs for every `seed`.
pub fn payload(seed: u32, len: usize) -> Vec<u8> {
    (0..len)
        .map(|i| (i as u32).wrapping_mul(31).wrapping_add(seed) as u8)
        .collect()
}
