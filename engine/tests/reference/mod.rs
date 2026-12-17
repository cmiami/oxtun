// SPDX-License-Identifier: MIT

//! A second WireGuard endpoint, written from the WireGuard paper on top of
//! the `snow` Noise library. It shares no WireGuard protocol code with
//! GotaTun; see tests/interop.rs.

#![allow(dead_code)]

use std::net::{Ipv4Addr, SocketAddr, UdpSocket};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::common::{Keys, PATIENCE};
use base64::Engine as _;
use base64::engine::general_purpose::STANDARD as BASE64;
use blake2::digest::consts::U16;
use blake2::digest::{Digest, KeyInit, Mac};
use blake2::{Blake2s256, Blake2sMac};
use snow::StatelessTransportState;

pub const NOISE: &str = "Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s";
pub const PROLOGUE: &[u8] = b"WireGuard v1 zx2c4 Jason@zx2c4.com";
pub const INITIATION: u8 = 1;
pub const RESPONSE: u8 = 2;
pub const DATA: u8 = 4;
pub const INITIATION_LEN: usize = 148;
pub const RESPONSE_LEN: usize = 92;
pub const LOCAL_INDEX: u32 = 0x5747_0001;

/// MAC1: BLAKE2s-128 keyed with HASH("mac1----" || receiver's public key).
pub fn mac1(receiver_public: &[u8], message: &[u8]) -> [u8; 16] {
    let key = Blake2s256::new()
        .chain_update(b"mac1----")
        .chain_update(receiver_public)
        .finalize();
    let mut mac = <Blake2sMac<U16> as KeyInit>::new_from_slice(&key).unwrap();
    Mac::update(&mut mac, message);
    mac.finalize().into_bytes().into()
}

pub fn tai64n_now() -> [u8; 12] {
    let now = SystemTime::now().duration_since(UNIX_EPOCH).unwrap();
    let mut stamp = [0u8; 12];
    stamp[..8].copy_from_slice(&((1u64 << 62) + 10 + now.as_secs()).to_be_bytes());
    stamp[8..].copy_from_slice(&now.subsec_nanos().to_be_bytes());
    stamp
}

/// The reference endpoint: one UDP socket and, after a handshake, a session.
///
/// Assertions on key-derived bytes compare without printing them, because
/// tests/live.rs runs this with a real identity.
pub struct Reference {
    pub socket: UdpSocket,
    pub private: Vec<u8>,
    pub public: Vec<u8>,
    pub engine_public: Vec<u8>,
    pub preshared_key: [u8; 32],
    pub session: Option<Session>,
}

pub struct Session {
    pub transport: StatelessTransportState,
    /// The engine's receiver index for this session.
    pub remote_index: u32,
    pub engine_addr: SocketAddr,
    pub send_counter: u64,
}

impl Reference {
    pub fn new(keys: &Keys, engine_public: &str, preshared_key: Option<&str>) -> Self {
        Self::bound("127.0.0.1:0", keys, engine_public, preshared_key)
    }

    /// As `new`, on a socket bound to `local`.
    pub fn bound(
        local: &str,
        keys: &Keys,
        engine_public: &str,
        preshared_key: Option<&str>,
    ) -> Self {
        let socket = UdpSocket::bind(local).unwrap();
        socket
            .set_read_timeout(Some(Duration::from_millis(200)))
            .unwrap();
        let mut psk = [0u8; 32];
        if let Some(key) = preshared_key {
            psk.copy_from_slice(&BASE64.decode(key).unwrap());
        }
        Self {
            socket,
            private: BASE64.decode(&keys.private).unwrap(),
            public: BASE64.decode(&keys.public).unwrap(),
            engine_public: BASE64.decode(engine_public).unwrap(),
            preshared_key: psk,
            session: None,
        }
    }

    pub fn port(&self) -> u16 {
        self.socket.local_addr().unwrap().port()
    }

    pub fn noise(&self) -> snow::Builder<'_> {
        snow::Builder::new(NOISE.parse().unwrap())
            .local_private_key(&self.private)
            .unwrap()
            .prologue(PROLOGUE)
            .unwrap()
            .psk(2, &self.preshared_key)
            .unwrap()
    }

    /// Receive the next datagram of the given message type, within `PATIENCE`.
    pub fn recv_message(&self, kind: u8) -> (Vec<u8>, SocketAddr) {
        let deadline = std::time::Instant::now() + PATIENCE;
        let mut buf = [0u8; 4096];
        loop {
            assert!(
                std::time::Instant::now() < deadline,
                "no type {kind} message from the engine"
            );
            match self.socket.recv_from(&mut buf) {
                Ok((n, from)) if n >= 4 && buf[..4] == [kind, 0, 0, 0] => {
                    return (buf[..n].to_vec(), from);
                }
                _ => continue,
            }
        }
    }

    /// Answer the engine's handshake initiation (the engine dials us).
    pub fn respond_to_handshake(&mut self) {
        let (initiation, from) = self.recv_message(INITIATION);
        self.answer_initiation(&initiation, from);
    }

    /// Answer a handshake initiation that has already been read.
    pub fn answer_initiation(&mut self, initiation: &[u8], from: SocketAddr) {
        assert_eq!(initiation.len(), INITIATION_LEN);
        assert!(
            initiation[116..132] == mac1(&self.public, &initiation[..116]),
            "the engine's MAC1 does not verify"
        );
        let remote_index = u32::from_le_bytes(initiation[4..8].try_into().unwrap());

        let mut noise = self.noise().build_responder().unwrap();
        let mut timestamp = [0u8; 64];
        let n = noise
            .read_message(&initiation[8..116], &mut timestamp)
            .expect("the engine's initiation does not decrypt");
        assert_eq!(n, 12, "payload should be a TAI64N timestamp");
        assert_eq!(timestamp[0], 0x40, "not a TAI64 label");
        assert!(
            noise.get_remote_static().unwrap() == &self.engine_public[..],
            "initiation came from an unexpected static key"
        );

        let mut response = vec![RESPONSE, 0, 0, 0];
        response.extend_from_slice(&LOCAL_INDEX.to_le_bytes());
        response.extend_from_slice(&remote_index.to_le_bytes());
        let mut noise_message = [0u8; 64];
        let n = noise.write_message(&[], &mut noise_message).unwrap();
        assert_eq!(n, 48);
        response.extend_from_slice(&noise_message[..n]);
        let mac = mac1(&self.engine_public, &response);
        response.extend_from_slice(&mac);
        response.extend_from_slice(&[0u8; 16]); // MAC2: not under load
        assert_eq!(response.len(), RESPONSE_LEN);
        self.socket.send_to(&response, from).unwrap();

        self.session = Some(Session {
            transport: noise.into_stateless_transport_mode().unwrap(),
            remote_index,
            engine_addr: from,
            send_counter: 0,
        });
    }

    /// Start a handshake with the engine (we dial the engine).
    pub fn initiate_handshake(&mut self, engine_port: u16) {
        self.initiate_handshake_with((Ipv4Addr::LOCALHOST, engine_port).into());
    }

    /// Start a handshake with a peer at any address.
    pub fn initiate_handshake_with(&mut self, engine_addr: SocketAddr) {
        let mut noise = self
            .noise()
            .remote_public_key(&self.engine_public)
            .unwrap()
            .build_initiator()
            .unwrap();

        let mut initiation = vec![INITIATION, 0, 0, 0];
        initiation.extend_from_slice(&LOCAL_INDEX.to_le_bytes());
        let mut noise_message = [0u8; 128];
        let n = noise
            .write_message(&tai64n_now(), &mut noise_message)
            .unwrap();
        assert_eq!(n, 108);
        initiation.extend_from_slice(&noise_message[..n]);
        let mac = mac1(&self.engine_public, &initiation);
        initiation.extend_from_slice(&mac);
        initiation.extend_from_slice(&[0u8; 16]);
        assert_eq!(initiation.len(), INITIATION_LEN);
        self.socket.send_to(&initiation, engine_addr).unwrap();

        let (response, from) = self.recv_message(RESPONSE);
        assert_eq!(response.len(), RESPONSE_LEN);
        assert_eq!(
            response[8..12],
            LOCAL_INDEX.to_le_bytes(),
            "response is for another session"
        );
        assert!(
            response[60..76] == mac1(&self.public, &response[..60]),
            "the engine's MAC1 does not verify"
        );
        let mut empty = [0u8; 16];
        let n = noise
            .read_message(&response[12..60], &mut empty)
            .expect("the engine's response does not decrypt");
        assert_eq!(n, 0);

        self.session = Some(Session {
            transport: noise.into_stateless_transport_mode().unwrap(),
            remote_index: u32::from_le_bytes(response[4..8].try_into().unwrap()),
            engine_addr: from,
            send_counter: 0,
        });
    }

    /// Encrypt and send one IP packet (or a keepalive if empty).
    pub fn send_packet(&mut self, packet: &[u8]) {
        let session = self.session.as_mut().unwrap();
        // WireGuard pads the plaintext to a multiple of 16 bytes.
        let mut plaintext = packet.to_vec();
        plaintext.resize(packet.len().next_multiple_of(16), 0);

        let mut message = vec![DATA, 0, 0, 0];
        message.extend_from_slice(&session.remote_index.to_le_bytes());
        message.extend_from_slice(&session.send_counter.to_le_bytes());
        let mut ciphertext = vec![0u8; plaintext.len() + 16];
        let n = session
            .transport
            .write_message(session.send_counter, &plaintext, &mut ciphertext)
            .unwrap();
        message.extend_from_slice(&ciphertext[..n]);
        session.send_counter += 1;
        self.socket.send_to(&message, session.engine_addr).unwrap();
    }

    /// Next datagram of any kind, if one arrives within the socket timeout.
    pub fn poll(&self) -> Option<(Vec<u8>, SocketAddr)> {
        let mut buf = [0u8; 4096];
        let (n, from) = self.socket.recv_from(&mut buf).ok()?;
        Some((buf[..n].to_vec(), from))
    }

    /// Plaintext length of a data message, if it authenticates under the
    /// current session.
    pub fn open_data(&self, message: &[u8]) -> Option<usize> {
        let session = self.session.as_ref()?;
        if message.len() < 32 || message[4..8] != LOCAL_INDEX.to_le_bytes() {
            return None;
        }
        let counter = u64::from_le_bytes(message[8..16].try_into().unwrap());
        let mut plaintext = vec![0u8; message.len()];
        session
            .transport
            .read_message(counter, &message[16..], &mut plaintext)
            .ok()
    }

    /// Receive and decrypt data messages until a non-empty IP packet arrives.
    pub fn recv_packet(&mut self) -> Vec<u8> {
        loop {
            let (message, _) = self.recv_message(DATA);
            let session = self.session.as_mut().unwrap();
            assert!(message.len() >= 32);
            assert_eq!(
                message[4..8],
                LOCAL_INDEX.to_le_bytes(),
                "data message is for another session"
            );
            let counter = u64::from_le_bytes(message[8..16].try_into().unwrap());
            let mut plaintext = vec![0u8; message.len()];
            let n = session
                .transport
                .read_message(counter, &message[16..], &mut plaintext)
                .expect("the engine's data message does not decrypt");
            if n == 0 {
                continue; // keepalive
            }
            // Strip the padding using the IPv4 total length.
            let total = u16::from_be_bytes([plaintext[2], plaintext[3]]) as usize;
            assert!(total <= n && n - total < 16, "bad padding");
            plaintext.truncate(total);
            return plaintext;
        }
    }
}
