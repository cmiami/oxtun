// SPDX-License-Identifier: MIT

//! Loopback micro-benchmark, not a network measurement: two engines in one
//! process, socketpairs as utuns, UDP over 127.0.0.1. Both directions of
//! crypto, both fake utuns and the generator share this machine's cores.
//!
//! Run with:
//!   cargo test --release --test throughput -- --ignored --nocapture

mod common;

use std::sync::atomic::{AtomicU64, Ordering};
use std::time::{Duration, Instant};

use common::*;

const PACKET_LEN: usize = 1400;
const TOTAL_BYTES: u64 = 200 * 1000 * 1000;
/// Packets in flight before the generator waits for the receiver; keeps the
/// socketpair queues from overflowing, since a full "utun" drops.
const WINDOW: u64 = 256;

#[test]
#[ignore = "benchmark; run explicitly in release mode"]
fn loopback_throughput() {
    // Per-packet trace logging would dominate the measurement.
    unsafe { oxtun_engine::oxtun_set_logger(None, std::ptr::null_mut(), 0) };
    let pair = Pair::start();
    deliver(&pair.a, &pair.b, &udp_v4(A_V4, B_V4, b"warm up"));
    pair.b.utun.drain();

    let packet = udp_v4(A_V4, B_V4, &payload(7, PACKET_LEN - 28));
    assert_eq!(packet.len(), PACKET_LEN);
    let target = TOTAL_BYTES / PACKET_LEN as u64;
    let received = AtomicU64::new(0);
    let mut sent = 0u64;
    let started = Instant::now();

    std::thread::scope(|scope| {
        scope.spawn(|| {
            while received.load(Ordering::Relaxed) < target {
                match pair.b.utun.recv(Duration::from_secs(2)) {
                    Some(p) if p.len() == PACKET_LEN => {
                        received.fetch_add(1, Ordering::Relaxed);
                    }
                    Some(_) => {}
                    // Lost packets leave the count short; stop waiting.
                    None => break,
                }
            }
        });

        let mut stalled_since = Instant::now();
        while received.load(Ordering::Relaxed) < target {
            let in_flight = sent.saturating_sub(received.load(Ordering::Relaxed));
            if in_flight < WINDOW && pair.a.utun.try_send(&packet) {
                sent += 1;
                stalled_since = Instant::now();
            } else if stalled_since.elapsed() > Duration::from_millis(200) {
                // Something in flight was dropped; forget it and move on.
                sent = received.load(Ordering::Relaxed);
                stalled_since = Instant::now();
            } else {
                std::hint::spin_loop();
            }
            if started.elapsed() > Duration::from_secs(120) {
                break;
            }
        }
    });

    let elapsed = started.elapsed().as_secs_f64();
    let delivered = received.load(Ordering::Relaxed);
    let megabytes = (delivered * PACKET_LEN as u64) as f64 / 1e6;
    println!(
        "loopback micro-benchmark: {megabytes:.0} MB in {elapsed:.2} s = {:.0} MB/s ({:.2} Gbit/s), \
         {delivered} packets of {PACKET_LEN} bytes delivered",
        megabytes / elapsed,
        megabytes * 8.0 / elapsed / 1000.0,
    );
    assert!(
        delivered >= target,
        "only {delivered} of {target} packets arrived"
    );

    let stats = pair.b.peer(&pair.a_keys.public);
    assert!(stats["rx_bytes"].as_u64().unwrap() >= TOTAL_BYTES);
}
