// SPDX-License-Identifier: MIT

//! Interoperability with a second WireGuard implementation.
//!
//! The reference endpoint below is written from the WireGuard paper on top of
//! the `snow` Noise library (`Noise_IKpsk2_25519_ChaChaPoly_BLAKE2s`): its
//! own message framing, MAC1, TAI64N timestamp, key derivation, session
//! indices and transport encryption. It shares no WireGuard protocol code
//! with GotaTun. Some primitive crates are common to both (curve25519-dalek,
//! RustCrypto's chacha20poly1305 in the handshake); the engine's transport
//! AEAD is `ring`, the reference's is RustCrypto.
//!
//! It talks to the engine over a real UDP socket on loopback, in both
//! handshake roles. It is not wireguard-go or the Linux kernel module.

mod common;
mod reference;

use std::time::Duration;

use common::*;
use reference::*;

/// Turn an ICMP echo request into its reply, as a host would.
fn echo_reply(request: &[u8]) -> Vec<u8> {
    assert_eq!(request[9], 1, "not ICMP");
    assert_eq!(request[20], 8, "not an echo request");
    assert!(checksum_is_valid(&request[..20]) && checksum_is_valid(&request[20..]));
    let mut reply = request.to_vec();
    let (source, destination) = (request[12..16].to_vec(), request[16..20].to_vec());
    reply[12..16].copy_from_slice(&destination);
    reply[16..20].copy_from_slice(&source);
    reply[20] = 0;
    // Type went from 8 to 0: adjust the ICMP checksum incrementally.
    let sum = u16::from_be_bytes([reply[22], reply[23]]);
    let (adjusted, carry) = sum.overflowing_add(0x0800);
    reply[22..24].copy_from_slice(&(adjusted + u16::from(carry)).to_be_bytes());
    reply
}

fn assert_is_echo_reply(reply: &[u8], request: &[u8]) {
    assert_eq!(reply.len(), request.len());
    assert!(checksum_is_valid(&reply[..20]), "bad IPv4 checksum");
    assert!(checksum_is_valid(&reply[20..]), "bad ICMP checksum");
    assert_eq!(reply[20], 0, "not an echo reply");
    assert_eq!(reply[12..16], request[16..20], "source address");
    assert_eq!(reply[16..20], request[12..16], "destination address");
    assert_eq!(
        reply[24..],
        request[24..],
        "identifier, sequence or payload"
    );
}

fn run_engine_dials_reference(preshared_key: Option<&str>) {
    let engine_keys = Keys::generate();
    let reference_keys = Keys::generate();
    let mut reference = Reference::new(&reference_keys, &engine_keys.public, preshared_key);

    let mut reference_peer = peer(&reference_keys.public, Some(reference.port()), B_IPS);
    if let Some(key) = preshared_key {
        reference_peer["preshared_key"] = key.into();
    }
    let engine = Tunnel::start(&config(&engine_keys, 0, vec![reference_peer]));

    // The engine initiates on start; the reference endpoint completes it.
    reference.respond_to_handshake();
    engine.wait_for_handshake(&reference_keys.public);

    // Ping through the tunnel: request in via the fake utun, reply back out.
    for sequence in 1..=3u16 {
        let request =
            icmp_echo_request(A_V4, B_V4, 0x4242, sequence, &payload(sequence.into(), 56));
        engine.utun.send(&request);
        let received = reference.recv_packet();
        assert_eq!(
            received, request,
            "the reference endpoint decrypted something else"
        );
        reference.send_packet(&echo_reply(&received));

        let reply = engine
            .utun
            .recv(PATIENCE)
            .expect("no echo reply from the tunnel");
        assert_is_echo_reply(&reply, &request);
    }

    let stats = engine.peer(&reference_keys.public);
    assert!(stats["last_handshake_age_secs"].as_u64().unwrap() < 30);
    assert!(stats["rx_bytes"].as_u64().unwrap() >= 3 * 84, "{stats}");
    assert!(stats["tx_bytes"].as_u64().unwrap() >= 3 * 84, "{stats}");
    assert_eq!(stats["endpoint"], format!("127.0.0.1:{}", reference.port()));
}

#[test]
fn engine_initiates_to_independent_implementation() {
    run_engine_dials_reference(None);
}

#[test]
fn engine_initiates_with_preshared_key() {
    run_engine_dials_reference(Some(&preshared_key()));
}

/// The MTU bounds the padding of a data message, which only the wire shows.
#[test]
fn reconfigure_applies_a_new_mtu() {
    let engine_keys = Keys::generate();
    let reference_keys = Keys::generate();
    let mut reference = Reference::new(&reference_keys, &engine_keys.public, None);
    let reference_port = reference.port();
    let document = |mtu: u16| {
        let peers = vec![peer(&reference_keys.public, Some(reference_port), B_IPS)];
        let mut document = config(&engine_keys, 0, peers);
        document["mtu"] = mtu.into();
        document
    };
    let engine = Tunnel::start(&document(1420));
    reference.respond_to_handshake();
    engine.wait_for_handshake(&reference_keys.public);

    // 1419 bytes pad to 1424, unless the MTU stops that at 1420.
    let packet = udp_v4(A_V4, B_V4, &payload(1, 1419 - 28));
    let data_message_len = || {
        engine.utun.send(&packet);
        loop {
            let (message, _) = reference.recv_message(DATA);
            if message.len() > 32 {
                return message.len();
            }
        }
    };
    assert_eq!(data_message_len(), 32 + 1420);
    engine.reconfigure(&document(1500)).unwrap();
    assert_eq!(data_message_len(), 32 + 1424);
    // The session was untouched by the change.
    assert!(engine.handshake_age(&reference_keys.public).is_some());
}

#[test]
fn engine_responds_to_independent_implementation() {
    let engine_keys = Keys::generate();
    let reference_keys = Keys::generate();
    let mut reference = Reference::new(&reference_keys, &engine_keys.public, None);

    // No endpoint: the engine waits to be dialled and learns the address.
    let engine = Tunnel::start(&config(
        &engine_keys,
        0,
        vec![peer(&reference_keys.public, None, B_IPS)],
    ));
    assert!(engine.peer(&reference_keys.public)["endpoint"].is_null());

    reference.initiate_handshake(engine.listen_port());

    // The initiator speaks first: a ping from the reference side to the engine.
    let request = icmp_echo_request(B_V4, A_V4, 0x1717, 1, &payload(1, 56));
    reference.send_packet(&request);
    let received = engine
        .utun
        .recv(PATIENCE)
        .expect("no echo request from the tunnel");
    assert_eq!(received, request);

    // The "host" behind the engine's utun answers.
    engine.utun.send(&echo_reply(&received));
    let reply = reference.recv_packet();
    assert_is_echo_reply(&reply, &request);

    let stats = engine.peer(&reference_keys.public);
    assert!(stats["last_handshake_age_secs"].is_u64(), "{stats}");
    assert_eq!(stats["endpoint"], format!("127.0.0.1:{}", reference.port()));

    // A corrupted data message is rejected and nothing reaches the utun.
    engine.utun.drain();
    let session = reference.session.as_mut().unwrap();
    let mut forged = vec![DATA, 0, 0, 0];
    forged.extend_from_slice(&session.remote_index.to_le_bytes());
    forged.extend_from_slice(&99u64.to_le_bytes());
    forged.extend_from_slice(&[0xAB; 64]);
    reference
        .socket
        .send_to(&forged, session.engine_addr)
        .unwrap();
    assert!(engine.utun.recv(Duration::from_millis(500)).is_none());
}

#[test]
fn engine_rejects_wrong_preshared_key_from_independent_implementation() {
    let engine_keys = Keys::generate();
    let reference_keys = Keys::generate();
    // The reference side uses a preshared key the engine does not have.
    let wrong = preshared_key();
    let reference = Reference::new(&reference_keys, &engine_keys.public, Some(&wrong));
    let mut reference_peer = peer(&reference_keys.public, Some(reference.port()), B_IPS);
    reference_peer["preshared_key"] = preshared_key().into();
    let engine = Tunnel::start(&config(&engine_keys, 0, vec![reference_peer]));

    // The initiation itself still decrypts (the PSK enters in message two)...
    let (initiation, from) = reference.recv_message(INITIATION);
    let mut noise = reference.noise().build_responder().unwrap();
    let mut timestamp = [0u8; 64];
    noise
        .read_message(&initiation[8..116], &mut timestamp)
        .unwrap();
    // ...but the engine must refuse a response keyed with the wrong PSK.
    let mut response = vec![RESPONSE, 0, 0, 0];
    response.extend_from_slice(&LOCAL_INDEX.to_le_bytes());
    response.extend_from_slice(&initiation[4..8]);
    let mut noise_message = [0u8; 64];
    let n = noise.write_message(&[], &mut noise_message).unwrap();
    response.extend_from_slice(&noise_message[..n]);
    let mac = mac1(&reference.engine_public, &response);
    response.extend_from_slice(&mac);
    response.extend_from_slice(&[0u8; 16]);
    reference.socket.send_to(&response, from).unwrap();

    std::thread::sleep(Duration::from_millis(700));
    assert_eq!(engine.handshake_age(&reference_keys.public), None);
}
