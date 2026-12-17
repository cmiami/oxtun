// SPDX-License-Identifier: MIT

//! What the I/O paths know about their own condition, shared with the
//! engine's supervisor and reported in the statistics.

use std::sync::atomic::{AtomicBool, AtomicU32, AtomicU64, Ordering};

use tokio::sync::Notify;

/// The low bit of `Health::transport`: the socket is up.
const UP: u64 = 1;

#[derive(Default)]
pub struct Health {
    /// The count of binds, shifted left by one, and `UP`. One word, so a
    /// socket that is already replaced cannot report its own death as the
    /// current one's, not even while the next one is being bound.
    transport: AtomicU64,
    /// The utun descriptor reached end of file: the interface is gone.
    tun_closed: AtomicBool,
    /// Interface index the UDP socket is bound to; 0 for none.
    bind_interface: AtomicU32,
    /// Wakes the supervisor.
    wake: Notify,
}

impl Health {
    /// A UDP socket is bound and its receive side has not failed.
    pub fn transport_up(&self) -> bool {
        self.transport.load(Ordering::Acquire) & UP != 0
    }

    /// A socket was bound; returns its generation.
    pub fn transport_bound(&self) -> u64 {
        self.next_generation(UP)
    }

    /// There is no socket: a bind failed or the device was suspended.
    pub fn transport_closed(&self) {
        self.next_generation(0);
    }

    fn next_generation(&self, up: u64) -> u64 {
        let next = |word: u64| ((word >> 1) + 1) << 1 | up;
        let previous = self
            .transport
            .update(Ordering::AcqRel, Ordering::Acquire, next);
        next(previous) >> 1
    }

    /// The socket of `generation` stopped working. Wakes the supervisor
    /// if that is still the current socket.
    pub fn transport_failed(&self, generation: u64) {
        let current = generation << 1 | UP;
        if self
            .transport
            .compare_exchange(current, current & !UP, Ordering::AcqRel, Ordering::Acquire)
            .is_ok()
        {
            self.wake.notify_one();
        }
    }

    #[cfg(test)]
    pub fn generation(&self) -> u64 {
        self.transport.load(Ordering::Acquire) >> 1
    }

    pub fn tun_closed(&self) -> bool {
        self.tun_closed.load(Ordering::Relaxed)
    }

    pub fn set_tun_closed(&self) {
        self.tun_closed.store(true, Ordering::Relaxed);
    }

    pub fn bind_interface(&self) -> u32 {
        self.bind_interface.load(Ordering::Relaxed)
    }

    pub fn set_bind_interface(&self, index: u32) {
        self.bind_interface.store(index, Ordering::Relaxed);
    }

    pub fn wake_supervisor(&self) {
        self.wake.notify_one();
    }

    pub async fn woken(&self) {
        self.wake.notified().await;
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn only_the_current_socket_can_take_the_transport_down() {
        let health = Health::default();
        assert!(!health.transport_up());
        let first = health.transport_bound();
        let second = health.transport_bound();
        health.transport_failed(first);
        assert!(health.transport_up(), "a replaced socket's error counted");
        health.transport_failed(second);
        assert!(!health.transport_up());

        let third = health.transport_bound();
        health.transport_closed();
        health.transport_failed(third);
        assert!(!health.transport_up());
    }
}
