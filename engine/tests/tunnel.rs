// SPDX-License-Identifier: MIT

//! Two engines in one process, joined by real UDP sockets on loopback and
//! driven only through the C ABI. Each has a datagram socketpair as its
//! "utun", so no test needs root.

mod common;

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::{Duration, Instant};

use common::*;
use serde_json::json;

#[test]
fn handshake_and_traffic_in_both_directions() {
    let pair = Pair::start();

    // A real IPv4 packet goes in one fake utun and comes out of the other,
    // byte for byte, behind the right address family header.
    let request = udp_v4(A_V4, B_V4, &payload(1, 1200));
    deliver(&pair.a, &pair.b, &request);
    let reply = udp_v4(B_V4, A_V4, &payload(2, 64));
    deliver(&pair.b, &pair.a, &reply);

    // IPv6 inside the tunnel, with the AF_INET6 header on both ends.
    deliver(&pair.a, &pair.b, &udp_v6(A_V6, B_V6, &payload(3, 900)));
    deliver(&pair.b, &pair.a, &udp_v6(B_V6, A_V6, &payload(4, 1)));

    // The largest packet the configured MTU allows.
    deliver(
        &pair.a,
        &pair.b,
        &udp_v4(A_V4, B_V4, &payload(5, 1420 - 28)),
    );

    for (tunnel, peer_key) in [
        (&pair.a, &pair.b_keys.public),
        (&pair.b, &pair.a_keys.public),
    ] {
        let stats = tunnel.stats();
        assert_ne!(stats["listen_port"], 0, "ephemeral port not reported");
        let peers = stats["peers"].as_array().unwrap();
        assert_eq!(peers.len(), 1);
        let peer = &peers[0];
        assert_eq!(peer["public_key"], **peer_key);
        let age = peer["last_handshake_age_secs"]
            .as_u64()
            .expect("no handshake");
        assert!(age < 30, "handshake is {age}s old");
        assert!(peer["rx_bytes"].as_u64().unwrap() > 0, "{peer}");
        assert!(peer["tx_bytes"].as_u64().unwrap() > 0, "{peer}");
        // Exactly the documented fields.
        let mut fields: Vec<_> = peer.as_object().unwrap().keys().cloned().collect();
        fields.sort();
        assert_eq!(
            fields,
            [
                "endpoint",
                "handshake_pending",
                "has_session",
                "last_handshake_age_secs",
                "public_key",
                "rx_bytes",
                "tx_bytes"
            ]
        );
    }

    let stats = pair.a.stats();
    assert_eq!(stats["transport_up"], true);
    assert_eq!(stats["tun_closed"], false);
    let peer = pair.a.peer(&pair.b_keys.public);
    assert_eq!(peer["has_session"], true);
    assert_eq!(peer["handshake_pending"], false);

    // A sent about 3.5 kB of payload towards B.
    let sent = pair.a.peer(&pair.b_keys.public)["tx_bytes"]
        .as_u64()
        .unwrap();
    let received = pair.b.peer(&pair.a_keys.public)["rx_bytes"]
        .as_u64()
        .unwrap();
    assert!(sent > 3000 && received > 3000, "tx {sent}, rx {received}");

    // A was given B's endpoint; B learned A's from the handshake.
    assert_eq!(
        pair.a.peer(&pair.b_keys.public)["endpoint"],
        format!("127.0.0.1:{}", pair.b.listen_port())
    );
    assert_eq!(
        pair.b.peer(&pair.a_keys.public)["endpoint"],
        format!("127.0.0.1:{}", pair.a.listen_port())
    );
}

#[test]
fn start_handshakes_without_any_traffic() {
    let pair = Pair::start();
    pair.a.wait_for_handshake(&pair.b_keys.public);
    pair.b.wait_for_handshake(&pair.a_keys.public);
}

#[test]
fn never_connected_peer_reports_null_handshake() {
    let keys = Keys::generate();
    let stranger = Keys::generate();
    // Nothing listens on this port.
    let tunnel = Tunnel::start(&config(
        &keys,
        0,
        vec![peer(&stranger.public, Some(free_port()), B_IPS)],
    ));
    let peer = tunnel.peer(&stranger.public);
    assert!(peer["last_handshake_age_secs"].is_null(), "{peer}");
    assert_eq!(peer["rx_bytes"], 0);
    assert_eq!(peer["has_session"], false);
    // It is being tried, though.
    wait_until("the attempt to show", || {
        tunnel.peer(&stranger.public)["handshake_pending"] == true
    });

    // A peer without an endpoint reports null for it.
    let tunnel = Tunnel::start(&config(
        &keys,
        0,
        vec![peer_without_endpoint(&stranger.public)],
    ));
    let peer = tunnel.peer(&stranger.public);
    assert!(peer["endpoint"].is_null());
    // Nothing to try without an address, and no socket trouble either.
    assert_eq!(peer["handshake_pending"], false);
    assert_eq!(tunnel.stats()["transport_up"], true);
}

#[test]
fn a_lost_session_keeps_its_handshake_age() {
    let mut pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"once"));
    std::thread::sleep(Duration::from_millis(1100));

    // B disappears and A's session is dropped (a rebind does at once what
    // GotaTun does to an idle session after 180 s).
    pair.b.stop();
    assert_eq!(pair.a.rebind(), 0);
    let peer = pair.a.peer(&pair.b_keys.public);
    assert_eq!(peer["has_session"], false, "{peer}");
    assert!(
        peer["last_handshake_age_secs"].as_u64().unwrap() >= 1,
        "{peer}"
    );
    // A is trying again and getting nowhere.
    wait_until("the new attempt to show", || {
        pair.a.peer(&pair.b_keys.public)["handshake_pending"] == true
    });
    let peer = pair.a.peer(&pair.b_keys.public);
    assert_eq!(peer["has_session"], false, "{peer}");
    assert!(peer["last_handshake_age_secs"].is_u64(), "{peer}");
}

/// The real thing behind `a_lost_session_keeps_its_handshake_age`: three
/// minutes of silence. `cargo test --release --test tunnel -- --ignored idle`
#[test]
#[ignore = "takes more than three minutes"]
fn idle_session_expires_but_its_handshake_age_keeps_counting() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"once"));
    let started = Instant::now();
    let mut expired_at = None;
    while started.elapsed() < Duration::from_secs(200) {
        std::thread::sleep(Duration::from_secs(1));
        let peer = pair.a.peer(&pair.b_keys.public);
        let age = peer["last_handshake_age_secs"]
            .as_u64()
            .unwrap_or_else(|| panic!("the age went null after {:?}: {peer}", started.elapsed()));
        assert!(age + 3 >= started.elapsed().as_secs(), "{peer}");
        if peer["has_session"] == false && expired_at.is_none() {
            expired_at = Some(started.elapsed().as_secs());
            assert_eq!(peer["handshake_pending"], false, "{peer}");
        }
    }
    let expired_at = expired_at.expect("the idle session never expired");
    println!("session dropped after {expired_at} s of silence; age kept counting to 200 s");
    assert!((175..=190).contains(&expired_at));
}

#[test]
fn a_port_lost_during_suspend_is_taken_back_without_help() {
    let keys = Keys::generate();
    let stranger = Keys::generate();
    let port = free_port();
    // The "peer": a plain socket that sees handshake initiations.
    let peer_socket = std::net::UdpSocket::bind("127.0.0.1:0").unwrap();
    peer_socket
        .set_read_timeout(Some(Duration::from_millis(100)))
        .unwrap();
    let peer_port = peer_socket.local_addr().unwrap().port();
    let initiation_arrives = |patience: Duration| {
        let end = Instant::now() + patience;
        let mut buf = [0u8; 256];
        while Instant::now() < end {
            if matches!(peer_socket.recv_from(&mut buf), Ok((148, _))) {
                return true;
            }
        }
        false
    };
    let tunnel = Tunnel::start(&config(
        &keys,
        port,
        vec![peer(&stranger.public, Some(peer_port), B_IPS)],
    ));
    assert!(initiation_arrives(PATIENCE));
    assert_eq!(tunnel.stats()["transport_up"], true);

    // Somebody takes the fixed port while the engine is suspended.
    assert_eq!(tunnel.suspend(), 0);
    assert_eq!(tunnel.stats()["transport_up"], false);
    let thief = std::net::UdpSocket::bind(("0.0.0.0", port)).unwrap();
    assert_eq!(tunnel.resume(), -1);
    let stats = tunnel.stats();
    assert_eq!(stats["transport_up"], false, "{stats}");
    // An explicit rebind fails the same way and changes nothing.
    assert_eq!(tunnel.rebind(), -1);
    while initiation_arrives(Duration::from_millis(300)) {}
    assert!(!initiation_arrives(Duration::from_secs(2)));

    // The port comes free. No further call is made.
    drop(thief);
    wait_until("the engine to take its port back", || {
        tunnel.stats()["transport_up"] == true
    });
    assert_eq!(tunnel.listen_port(), port);
    assert!(initiation_arrives(PATIENCE), "no handshake after recovery");

    // The outage was logged once, not once per retry.
    let outage = format!("no UDP transport (listen port {port})");
    let lines = captured_logs()
        .into_iter()
        .filter(|(_, line)| line.contains(&outage))
        .count();
    assert_eq!(lines, 1);
}

#[test]
fn a_closed_tun_is_reported() {
    use std::os::fd::AsRawFd;
    // A stream socket whose peer is gone reads as end of file, as a
    // destroyed interface does; the datagram socketpair never does.
    let (engine_end, test_end) = std::os::unix::net::UnixStream::pair().unwrap();
    drop(test_end);
    let keys = Keys::generate();
    let other = Keys::generate();
    // GotaTun reads the tun only while the device has a peer.
    let peers = vec![peer(&other.public, None, B_IPS)];
    let document = std::ffi::CString::new(config(&keys, 0, peers).to_string()).unwrap();
    let handle = unsafe {
        oxtun_engine::oxtun_start(
            document.as_ptr(),
            engine_end.as_raw_fd(),
            std::ptr::null_mut(),
        )
    };
    assert!(!handle.is_null());
    let tun_closed = || {
        let stats = oxtun_engine::oxtun_stats_json(handle);
        let text = unsafe { std::ffi::CStr::from_ptr(stats) }
            .to_str()
            .unwrap()
            .to_owned();
        unsafe { oxtun_engine::oxtun_string_free(stats) };
        serde_json::from_str::<serde_json::Value>(&text).unwrap()["tun_closed"] == true
    };
    wait_until("the closed tun to be noticed", tun_closed);
    oxtun_engine::oxtun_stop(handle);
}

#[test]
fn packets_for_a_peer_without_endpoint_do_not_flood_the_log() {
    let keys = Keys::generate();
    let stranger = Keys::generate();
    let tunnel = Tunnel::start(&config(&keys, 0, vec![peer(&stranger.public, None, B_IPS)]));
    let marker = "peer that has no endpoint";
    let count = || {
        captured_logs()
            .iter()
            .filter(|(_, line)| line.contains(marker))
            .count()
    };
    let before = count();
    for _ in 0..200 {
        tunnel.utun.send(&udp_v4(A_V4, B_V4, b"x"));
    }
    std::thread::sleep(Duration::from_millis(800));
    // One line at most (none if another test logged it moments ago).
    assert!(count() - before <= 1, "{} lines", count() - before);
    let logs = captured_logs();
    assert!(logs.iter().all(|(_, line)| !line.contains("No endpoint")));
    assert!(
        logs.iter()
            .filter(|(_, line)| line.contains(marker))
            .all(|(level, _)| *level == 1)
    );
}

fn loopback_index() -> u32 {
    unsafe { libc::if_nametoindex(c"lo0".as_ptr()) }
}

#[test]
fn the_udp_socket_can_be_bound_to_an_interface() {
    let a_keys = Keys::generate();
    let b_keys = Keys::generate();
    let b = Tunnel::start(&config(&b_keys, 0, vec![peer(&a_keys.public, None, A_IPS)]));
    let a_config = |interface: u32| {
        let mut document = config(
            &a_keys,
            0,
            vec![peer(&b_keys.public, Some(b.listen_port()), B_IPS)],
        );
        document["bind_interface_index"] = json!(interface);
        document
    };

    // Bound to loopback, a loopback peer is reachable in both directions.
    let a = Tunnel::start(&a_config(loopback_index()));
    deliver(&a, &b, &udp_v4(A_V4, B_V4, b"bound"));
    deliver(&b, &a, &udp_v4(B_V4, A_V4, b"and back"));

    // An interface that does not exist: no socket, and every call that
    // leaves the engine without one says so, however often it is repeated.
    let why = a.reconfigure_incomplete(&a_config(0x7fff_fff0));
    assert!(why.starts_with("configuration applied"), "{why}");
    assert_eq!(a.stats()["transport_up"], false);
    for _ in 0..3 {
        assert_eq!(a.rebind(), -1);
        let why = a.reconfigure_incomplete(&a_config(9999));
        assert!(why.starts_with("configuration applied"), "{why}");
        let why = a.reconfigure_incomplete(&a_config(9999));
        assert!(why.starts_with("configuration applied"), "{why}");
        assert_eq!(a.stats()["transport_up"], false);
    }
    assert_eq!(a.suspend(), 0);
    assert_eq!(a.resume(), -1);
    assert_eq!(a.resume(), -1, "still no socket");
    assert_eq!(a.stats()["transport_up"], false);

    // Pointed back at a real one, it binds and handshakes again.
    a.reconfigure(&a_config(loopback_index())).unwrap();
    assert_eq!(a.stats()["transport_up"], true);
    deliver(&a, &b, &udp_v4(A_V4, B_V4, b"bound again"));

    // 0 and absent both mean unbound.
    a.reconfigure(&a_config(0)).unwrap();
    deliver(&a, &b, &udp_v4(A_V4, B_V4, b"unbound"));
}

#[test]
fn the_largest_mtu_carries_full_packets_both_ways() {
    let a_keys = Keys::generate();
    let b_keys = Keys::generate();
    let with_mtu = |mut document: serde_json::Value| {
        document["mtu"] = json!(4064);
        document
    };
    let b = Tunnel::start(&with_mtu(config(
        &b_keys,
        0,
        vec![peer(&a_keys.public, None, A_IPS)],
    )));
    let a = Tunnel::start(&with_mtu(config(
        &a_keys,
        0,
        vec![peer(&b_keys.public, Some(b.listen_port()), B_IPS)],
    )));
    // 4064 bytes of IP packet: 20 IPv4 + 8 UDP + payload.
    let full = payload(7, 4064 - 28);
    deliver(&a, &b, &udp_v4(A_V4, B_V4, &full));
    deliver(&b, &a, &udp_v4(B_V4, A_V4, &full));

    // One more than the limit is refused up front, also on reconfigure.
    let mut too_big = config(&a_keys, 0, vec![]);
    too_big["mtu"] = json!(4065);
    assert_eq!(
        a.reconfigure(&too_big).unwrap_err(),
        "mtu: 4065 is outside the supported range 68..=4064"
    );
    let twice = vec![
        peer(&b_keys.public, None, B_IPS),
        peer(&b_keys.public, None, C_IPS),
    ];
    assert_eq!(
        a.reconfigure(&config(&a_keys, 0, twice)).unwrap_err(),
        "peers[1].public_key: duplicates an earlier peer"
    );
    deliver(&a, &b, &udp_v4(A_V4, B_V4, b"unchanged"));
}

fn peer_without_endpoint(public_key: &str) -> serde_json::Value {
    peer(public_key, None, B_IPS)
}

#[test]
fn packets_outside_allowed_ips_are_dropped() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"warm up"));

    // No peer of A routes 10.99.0.3.
    assert_not_delivered(&pair.a, &pair.b, &udp_v4(A_V4, C_V4, b"unrouted"));
    // B only accepts 10.99.0.1 as a source address from A.
    assert_not_delivered(&pair.a, &pair.b, &udp_v4(C_V4, B_V4, b"spoofed"));

    // Garbage on the utun is skipped and the device keeps working.
    pair.a.utun.try_send_raw(&[0, 0, 0, 2]);
    pair.a.utun.try_send_raw(&[0, 0, 0, 2, 0x45, 0]);
    pair.a.utun.try_send_raw(&[0, 0, 0, 30, 0x45, 0, 0, 20]);
    pair.a.utun.try_send_raw(&[9; 64]);
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"still alive"));
}

#[test]
fn preshared_keys_must_match() {
    let a_keys = Keys::generate();
    let b_keys = Keys::generate();
    let psk = preshared_key();
    let with_psk = |mut peer: serde_json::Value, psk: &str| {
        peer["preshared_key"] = json!(psk);
        peer
    };

    let b = Tunnel::start(&config(
        &b_keys,
        0,
        vec![with_psk(peer(&a_keys.public, None, A_IPS), &psk)],
    ));
    let b_peer = |psk: &str| with_psk(peer(&b_keys.public, Some(b.listen_port()), B_IPS), psk);

    // A starts with the wrong key: no handshake can complete.
    let a = Tunnel::start(&config(&a_keys, 0, vec![b_peer(&preshared_key())]));
    assert_not_delivered(&a, &b, &udp_v4(A_V4, B_V4, b"wrong psk"));
    assert_eq!(a.handshake_age(&b_keys.public), None);

    // Reconfiguring only the preshared key fixes it.
    a.reconfigure(&config(&a_keys, 0, vec![b_peer(&psk)]))
        .unwrap();
    deliver(&a, &b, &udp_v4(A_V4, B_V4, b"right psk"));
    deliver(&b, &a, &udp_v4(B_V4, A_V4, b"and back"));
}

#[test]
fn reconfigure_keeps_sessions_of_unchanged_peers() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, &payload(1, 500)));
    let before = pair.a.peer(&pair.b_keys.public);

    // The same document again, then one with a keepalive and an extra route.
    pair.a
        .reconfigure(&pair.a_config(vec![pair.b_as_peer()]))
        .unwrap();
    let mut changed = pair.b_as_peer();
    changed["persistent_keepalive"] = json!(25);
    changed["allowed_ips"] = json!(["10.99.0.2/32", "fd99::2/128", "10.99.7.0/24"]);
    pair.a.reconfigure(&pair.a_config(vec![changed])).unwrap();

    // Checked at once: a reset session would report null and zero counters
    // until the next handshake.
    let after = pair.a.peer(&pair.b_keys.public);
    assert!(after["last_handshake_age_secs"].is_u64(), "{after}");
    assert!(after["tx_bytes"].as_u64() >= before["tx_bytes"].as_u64());
    assert!(after["tx_bytes"].as_u64().unwrap() > 500);
    assert_eq!(after["endpoint"], before["endpoint"]);

    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, &payload(2, 500)));
    // The added route is live: B rejects the source, but A now encrypts it.
    let tx_before = pair.a.peer(&pair.b_keys.public)["tx_bytes"]
        .as_u64()
        .unwrap();
    pair.a.utun.send(&udp_v4(
        A_V4,
        "10.99.7.7".parse().unwrap(),
        &payload(3, 300),
    ));
    wait_until("the new route to carry traffic", || {
        pair.a.peer(&pair.b_keys.public)["tx_bytes"]
            .as_u64()
            .unwrap()
            >= tx_before + 300
    });
}

#[test]
fn reconfigure_follows_a_peer_to_a_new_port() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"before"));
    let old_port = pair.b.listen_port();

    // B moves to another port. A still sends to the old one.
    let new_port = free_port();
    assert_ne!(new_port, old_port);
    pair.b
        .reconfigure(&config(
            &pair.b_keys,
            new_port,
            vec![peer(&pair.a_keys.public, None, A_IPS)],
        ))
        .unwrap();
    assert_eq!(pair.b.listen_port(), new_port);
    assert_not_delivered(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"old port"));

    // Pointing A at the new port restores traffic.
    pair.a
        .reconfigure(&pair.a_config(vec![peer(&pair.b_keys.public, Some(new_port), B_IPS)]))
        .unwrap();
    assert_eq!(
        pair.a.peer(&pair.b_keys.public)["endpoint"],
        format!("127.0.0.1:{new_port}")
    );
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"new port"));
    deliver(&pair.b, &pair.a, &udp_v4(B_V4, A_V4, b"and back"));
}

#[test]
fn reconfigure_adds_and_removes_peers() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"b is up"));

    let c_keys = Keys::generate();
    let c = Tunnel::start(&config(
        &c_keys,
        0,
        vec![peer(&pair.a_keys.public, None, A_IPS)],
    ));
    let c_peer = peer(&c_keys.public, Some(c.listen_port()), C_IPS);

    // Add C. B's session must survive it.
    let b_before = pair.a.peer(&pair.b_keys.public);
    pair.a
        .reconfigure(&pair.a_config(vec![pair.b_as_peer(), c_peer.clone()]))
        .unwrap();
    let stats = pair.a.stats();
    let order: Vec<_> = stats["peers"]
        .as_array()
        .unwrap()
        .iter()
        .map(|p| p["public_key"].as_str().unwrap().to_owned())
        .collect();
    assert_eq!(
        order,
        [pair.b_keys.public.clone(), c_keys.public.clone()],
        "config order"
    );
    assert!(pair.a.handshake_age(&pair.b_keys.public).is_some());
    assert!(pair.a.peer(&pair.b_keys.public)["tx_bytes"].as_u64() >= b_before["tx_bytes"].as_u64());
    // The new peer is dialled without waiting for traffic.
    pair.a.wait_for_handshake(&c_keys.public);
    deliver(&pair.a, &c, &udp_v4(A_V4, C_V4, b"hello c"));
    deliver(&c, &pair.a, &udp_v4(C_V4, A_V4, b"hello a"));
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"b still up"));

    // Remove B, keep C.
    pair.a.reconfigure(&pair.a_config(vec![c_peer])).unwrap();
    assert_eq!(pair.a.stats()["peers"].as_array().unwrap().len(), 1);
    assert_not_delivered(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"b removed"));
    deliver(&pair.a, &c, &udp_v4(A_V4, C_V4, b"c remains"));

    // Remove everyone.
    pair.a.reconfigure(&pair.a_config(vec![])).unwrap();
    assert!(pair.a.stats()["peers"].as_array().unwrap().is_empty());
    assert_not_delivered(&pair.a, &c, &udp_v4(A_V4, C_V4, b"c removed"));
}

#[test]
fn reconfigure_applies_a_new_private_key() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"old key"));

    let new_keys = Keys::generate();
    pair.a
        .reconfigure(&config(&new_keys, 0, vec![pair.b_as_peer()]))
        .unwrap();
    // B does not know the new identity yet.
    assert_not_delivered(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"unknown key"));

    pair.b
        .reconfigure(&config(
            &pair.b_keys,
            0,
            vec![peer(&new_keys.public, None, A_IPS)],
        ))
        .unwrap();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"new key"));
    deliver(&pair.b, &pair.a, &udp_v4(B_V4, A_V4, b"and back"));
    assert!(pair.b.handshake_age(&new_keys.public).is_some());
}

#[test]
fn rejected_reconfigure_changes_nothing() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"before"));

    let error = pair.a.reconfigure(&json!({"peers": []})).unwrap_err();
    assert_eq!(error, "private_key: missing");
    let mut bad = pair.b_as_peer();
    bad["endpoint"] = json!("vpn.example.com:51820");
    let error = pair.a.reconfigure(&pair.a_config(vec![bad])).unwrap_err();
    assert!(error.starts_with("peers[0].endpoint: "), "{error}");

    // A port somebody else holds: reported, and the old socket comes back.
    let holder = std::net::UdpSocket::bind("[::]:0").unwrap();
    let taken = holder.local_addr().unwrap().port();
    let old_port = pair.b.listen_port();
    let b_peers = vec![peer(&pair.a_keys.public, None, A_IPS)];
    let error = pair
        .b
        .reconfigure(&config(&pair.b_keys, taken, b_peers.clone()))
        .unwrap_err();
    assert!(
        error.starts_with(&format!("failed to listen on port {taken}: ")),
        "{error}"
    );
    drop(holder);

    assert_eq!(pair.a.stats()["peers"].as_array().unwrap().len(), 1);
    // B's requested port was 0, so restoring means "any port": A is told
    // where B went, as the extension would after such a failure.
    let b_port = pair.b.listen_port();
    assert_ne!(b_port, taken);
    let _ = old_port;
    pair.a
        .reconfigure(&pair.a_config(vec![peer(&pair.b_keys.public, Some(b_port), B_IPS)]))
        .unwrap();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"after"));
}

#[test]
fn start_without_peers_then_add_one() {
    let a_keys = Keys::generate();
    let b_keys = Keys::generate();
    let a = Tunnel::start(&json!({ "private_key": a_keys.private }));
    assert!(a.stats()["peers"].as_array().unwrap().is_empty());

    let b = Tunnel::start(&config(&b_keys, 0, vec![peer(&a_keys.public, None, A_IPS)]));
    a.reconfigure(&config(
        &a_keys,
        0,
        vec![peer(&b_keys.public, Some(b.listen_port()), B_IPS)],
    ))
    .unwrap();
    assert_ne!(a.listen_port(), 0);
    deliver(&a, &b, &udp_v4(A_V4, B_V4, b"first peer"));
    deliver(&b, &a, &udp_v4(B_V4, A_V4, b"and back"));
}

#[test]
fn suspend_stops_traffic_and_resume_handshakes_again() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"before sleep"));

    assert_eq!(pair.a.suspend(), 0);
    assert_eq!(pair.a.suspend(), 0, "suspending twice is fine");
    assert_not_delivered(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"asleep"));
    assert_not_delivered(&pair.b, &pair.a, &udp_v4(B_V4, A_V4, b"asleep"));
    // Configuration and statistics stay available while suspended.
    assert_eq!(pair.a.stats()["peers"].as_array().unwrap().len(), 1);
    // Rebinding a suspended engine must not wake it.
    assert_eq!(pair.a.rebind(), 0);
    assert_not_delivered(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"still asleep"));

    assert_eq!(pair.a.resume(), 0);
    // Resume dropped the old session, so a non-null age is a new handshake,
    // and it happens without any tunnel traffic.
    pair.a.wait_for_handshake(&pair.b_keys.public);
    assert!(pair.a.handshake_age(&pair.b_keys.public).unwrap() < 5);
    assert_eq!(pair.a.resume(), 0, "resuming twice is fine");

    // B still held the old session; traffic it starts must work too.
    deliver(&pair.b, &pair.a, &udp_v4(B_V4, A_V4, b"b speaks first"));
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"after wake"));
}

#[test]
fn reconfigure_while_suspended_applies_on_resume() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"before"));
    assert_eq!(pair.a.suspend(), 0);

    let c_keys = Keys::generate();
    let c = Tunnel::start(&config(
        &c_keys,
        0,
        vec![peer(&pair.a_keys.public, None, A_IPS)],
    ));
    pair.a
        .reconfigure(&pair.a_config(vec![peer(&c_keys.public, Some(c.listen_port()), C_IPS)]))
        .unwrap();
    assert_not_delivered(&pair.a, &c, &udp_v4(A_V4, C_V4, b"asleep"));

    assert_eq!(pair.a.resume(), 0);
    deliver(&pair.a, &c, &udp_v4(A_V4, C_V4, b"new peer after wake"));
}

#[test]
fn rebind_keeps_the_port_and_handshakes_again() {
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"before"));
    let port = pair.a.listen_port();
    let tx_before = pair.a.peer(&pair.b_keys.public)["tx_bytes"].clone();

    assert_eq!(pair.a.rebind(), 0);
    assert_eq!(pair.a.listen_port(), port, "ephemeral port must be kept");
    pair.a.wait_for_handshake(&pair.b_keys.public);
    assert!(pair.a.handshake_age(&pair.b_keys.public).unwrap() < 5);

    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"after"));
    deliver(&pair.b, &pair.a, &udp_v4(B_V4, A_V4, b"and back"));
    // Byte counters are cumulative across a rebind.
    let tx_after = pair.a.peer(&pair.b_keys.public)["tx_bytes"].clone();
    assert!(
        tx_after.as_u64() > tx_before.as_u64(),
        "{tx_before} -> {tx_after}"
    );

    // Repeated rebinds (a flapping network) stay healthy.
    for _ in 0..5 {
        assert_eq!(pair.a.rebind(), 0);
    }
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"after flapping"));
}

#[test]
fn stop_while_traffic_flows() {
    let mut pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"warm up"));

    let running = Arc::new(AtomicBool::new(true));
    let handle = pair.a.handle as usize;
    std::thread::scope(|scope| {
        // Flood A's utun, drain B's, and poll stats, all during the stop.
        scope.spawn(|| {
            let packet = udp_v4(A_V4, B_V4, &payload(9, 1200));
            while running.load(Ordering::Relaxed) {
                // Fails once the engine has closed its end; that is expected.
                if pair.a.utun.send_result(&packet).is_err() {
                    std::thread::sleep(Duration::from_millis(1));
                }
            }
        });
        scope.spawn(|| {
            while running.load(Ordering::Relaxed) {
                pair.b.utun.recv(Duration::from_millis(20));
            }
        });
        scope.spawn(|| {
            while running.load(Ordering::Relaxed) {
                // NULL after the stop, a document before; never a crash.
                let stats = oxtun_engine::oxtun_stats_json(handle as *mut _);
                unsafe { oxtun_engine::oxtun_string_free(stats) };
            }
        });

        std::thread::sleep(Duration::from_millis(300));
        let started = Instant::now();
        oxtun_engine::oxtun_stop(handle as *mut _);
        let took = started.elapsed();
        assert!(took < Duration::from_secs(5), "stop took {took:?}");
        std::thread::sleep(Duration::from_millis(100));
        running.store(false, Ordering::Relaxed);
    });

    // The handle is dead: every call fails cleanly.
    assert!(oxtun_engine::oxtun_stats_json(pair.a.handle).is_null());
    assert_eq!(pair.a.rebind(), -1);
    assert_eq!(pair.a.suspend(), -1);
    assert_eq!(pair.a.resume(), -1);
    assert!(pair.a.reconfigure(&pair.a_config(vec![])).is_err());
    pair.a.stop();

    // The engine closed its duplicate of the descriptor (the harness closed
    // the original right after start), so the socketpair has no peer left.
    wait_until("the engine's utun descriptor to close", || {
        pair.a.utun.send_result(&udp_v4(A_V4, B_V4, b"x")).is_err()
    });

    // B is unaffected and can be stopped normally.
    assert_eq!(pair.b.stats()["peers"].as_array().unwrap().len(), 1);
}

#[test]
fn many_engines_start_and_stop() {
    for _ in 0..20 {
        let pair = Pair::start();
        deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"cycle"));
    }
}

#[test]
fn start_fails_cleanly_when_the_port_is_taken() {
    // The IPv4-only holder matters: macOS lets a dual-stack socket bind next
    // to it and then starves that socket of IPv4 traffic.
    for holder_addr in ["[::]:0", "0.0.0.0:0"] {
        let holder = std::net::UdpSocket::bind(holder_addr).unwrap();
        let taken = holder.local_addr().unwrap().port();
        let keys = Keys::generate();
        let other = Keys::generate();
        let peers = vec![peer(&other.public, None, B_IPS)];
        let error = Tunnel::try_start(&config(&keys, taken, peers))
            .err()
            .expect("start should fail");
        assert!(
            error.starts_with("failed to start the WireGuard device: "),
            "{holder_addr}: {error}"
        );
        println!("{error}");
    }
}

#[test]
fn logs_reach_the_callback_without_key_material() {
    let pair = Pair::start();
    let psk = preshared_key();
    let mut b_peer = pair.b_as_peer();
    b_peer["preshared_key"] = json!(psk);
    // Exercise the paths that handle secrets, including a failing one.
    pair.a.reconfigure(&pair.a_config(vec![b_peer])).unwrap();
    let mut broken = pair.a_config(vec![]);
    broken["private_key"] = json!(&pair.a_keys.private[..40]);
    pair.a.reconfigure(&broken).unwrap_err();
    assert_eq!(pair.a.rebind(), 0);
    pair.a.utun.send(&udp_v4(A_V4, B_V4, b"log me"));
    std::thread::sleep(Duration::from_millis(300));

    let logs = captured_logs();
    assert!(
        logs.iter()
            .any(|(level, line)| *level == 2 && line.contains("WireGuard device started")),
        "engine info line missing"
    );
    assert!(
        logs.iter().any(|(_, line)| line.starts_with("gotatun")),
        "GotaTun's own events are not forwarded"
    );
    assert!(logs.iter().all(|(level, _)| (0..=4).contains(level)));

    let secrets = known_secrets();
    assert!(secrets.len() >= 3);
    for (_, line) in &logs {
        for secret in &secrets {
            assert!(
                !line.contains(secret.as_str()),
                "key material in log: {line}"
            );
            // Also not a recognisable prefix of it.
            assert!(!line.contains(&secret[..20]), "key prefix in log: {line}");
        }
    }
}
