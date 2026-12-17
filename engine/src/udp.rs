// SPDX-License-Identifier: MIT

//! UDP socket binding for the device.
//!
//! GotaTun's default factory binds one dual-stack socket to `[::]:port`. On
//! macOS that bind succeeds even when another process already holds the same
//! port on an IPv4 socket (`0.0.0.0:port`), and the kernel's choice of an
//! ephemeral port for `[::]:0` does not avoid such ports either. The older
//! IPv4 socket then receives every IPv4 datagram for the port, so a peer's
//! replies never reach the tunnel and no handshake completes.
//!
//! This factory claims the port on IPv4 first and holds that claim while the
//! dual-stack socket is bound. Afterwards the dual-stack socket owns the port
//! for both families.
//!
//! It also binds the socket to a network interface when asked to, and tells
//! the engine when the socket stops receiving: GotaTun ends its receive task
//! on the first error and nothing else would notice.

use std::io;
use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr, UdpSocket as StdUdpSocket};
use std::os::fd::{AsFd, AsRawFd};
use std::sync::Arc;
use std::time::Duration;

use gotatun::packet::{Packet, PacketBufPool};
use gotatun::udp::socket::{SockOpt, UdpSocket};
use gotatun::udp::{UdpRecv, UdpTransportFactory, UdpTransportFactoryParams};

use crate::health::Health;

/// How often to pick a new ephemeral port when the IPv4 choice turns out to
/// be taken on IPv6.
const EPHEMERAL_ATTEMPTS: usize = 16;
/// A port that is really in use fails after about a quarter of a second.
const SAME_PORT_RETRIES: usize = 25;
const SAME_PORT_RETRY_DELAY: Duration = Duration::from_millis(10);

pub struct DualStackUdpFactory {
    pub health: Arc<Health>,
}

impl UdpTransportFactory for DualStackUdpFactory {
    type Send = UdpSocket;
    type Recv = Watched<UdpSocket>;

    async fn bind(
        &mut self,
        params: &UdpTransportFactoryParams,
    ) -> io::Result<(Self::Send, Self::Recv)> {
        // GotaTun never asks for a specific address (`params.addr`).
        let interface = self.health.bind_interface();
        match bind_dual_stack_patiently(params.port, interface).await {
            Ok(socket) => {
                let receiver = Watched {
                    inner: socket.clone(),
                    health: Arc::clone(&self.health),
                    generation: self.health.transport_bound(),
                };
                Ok((socket, receiver))
            }
            Err(e) => {
                // GotaTun closed the previous socket before asking.
                self.health.transport_closed();
                Err(e)
            }
        }
    }
}

/// A receiver that reports its first error to the engine.
pub struct Watched<R> {
    inner: R,
    health: Arc<Health>,
    generation: u64,
}

impl<R: UdpRecv> UdpRecv for Watched<R> {
    type RecvManyBuf = ();

    async fn recv_from(&mut self, pool: &mut PacketBufPool) -> io::Result<(Packet, SocketAddr)> {
        let received = self.inner.recv_from(pool).await;
        if let Err(e) = &received {
            tracing::warn!("UDP receive failed: {e}; reopening the socket");
            self.health.transport_failed(self.generation);
        }
        received
    }
}

/// Send and receive only through the interface with this index.
fn bind_to_interface(socket: &UdpSocket, index: u32) -> io::Result<()> {
    let index = index as libc::c_int;
    // On a dual-stack socket this option also governs IPv4 (v4-mapped)
    // traffic; IP_BOUND_IF is refused there with EINVAL.
    // SAFETY: the descriptor is open and the option value is a c_int.
    let status = unsafe {
        libc::setsockopt(
            socket.as_fd().as_raw_fd(),
            libc::IPPROTO_IPV6,
            libc::IPV6_BOUND_IF,
            (&raw const index).cast(),
            size_of::<libc::c_int>() as libc::socklen_t,
        )
    };
    if status == 0 {
        Ok(())
    } else {
        Err(io::Error::last_os_error())
    }
}

/// `bind_dual_stack`, giving a just-closed socket time to let go of the port.
///
/// A rebind asks for the port the device had a moment ago. GotaTun aborts the
/// tasks that hold the old socket without waiting for them, so the port can
/// still be taken for an instant.
async fn bind_dual_stack_patiently(port: u16, interface: u32) -> io::Result<UdpSocket> {
    let mut attempts_left = if port == 0 { 0 } else { SAME_PORT_RETRIES };
    loop {
        match bind_dual_stack(port, interface) {
            Err(e) if e.kind() == io::ErrorKind::AddrInUse && attempts_left > 0 => {
                attempts_left -= 1;
                tokio::time::sleep(SAME_PORT_RETRY_DELAY).await;
            }
            result => return result,
        }
    }
}

/// Bind `[::]:port` for IPv4 and IPv6, on a port free in both families, and
/// to the interface with index `interface` unless that is 0.
fn bind_dual_stack(port: u16, interface: u32) -> io::Result<UdpSocket> {
    let attempts = if port == 0 { EPHEMERAL_ATTEMPTS } else { 1 };
    let mut last_error = None;

    for _ in 0..attempts {
        // Fails with EADDRINUSE if any IPv4 socket has the port; with port 0
        // the kernel picks one that is free on IPv4.
        let claim = StdUdpSocket::bind((Ipv4Addr::UNSPECIFIED, port))?;
        let port = claim.local_addr()?.port();

        let bound = UdpSocket::bind(
            SocketAddr::new(IpAddr::V6(Ipv6Addr::UNSPECIFIED), port),
            SockOpt {
                only_v6: Some(false),
                ..SockOpt::default()
            },
        );
        // Released only now: nobody could take the IPv4 side in between.
        drop(claim);

        match bound {
            Ok(socket) => {
                if interface != 0 {
                    bind_to_interface(&socket, interface)?;
                }
                return Ok(socket);
            }
            // Taken on IPv6 only; an ephemeral request can try another port.
            Err(e) if e.kind() == io::ErrorKind::AddrInUse => last_error = Some(e),
            Err(e) => return Err(e),
        }
    }

    Err(last_error.unwrap_or_else(|| io::ErrorKind::AddrInUse.into()))
}

#[cfg(test)]
mod tests {
    use super::*;

    fn runtime() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
    }

    #[test]
    fn explicit_port_held_on_ipv4_is_refused() {
        runtime().block_on(async {
            // Plain GotaTun would bind next to this socket and go deaf on IPv4.
            let holder = StdUdpSocket::bind("0.0.0.0:0").unwrap();
            let port = holder.local_addr().unwrap().port();
            let error = bind_dual_stack(port, 0).err().expect("bind should fail");
            assert_eq!(error.kind(), io::ErrorKind::AddrInUse);
        });
    }

    #[test]
    fn explicit_port_held_on_ipv6_is_refused() {
        runtime().block_on(async {
            let holder = StdUdpSocket::bind("[::]:0").unwrap();
            let port = holder.local_addr().unwrap().port();
            let error = bind_dual_stack(port, 0).err().expect("bind should fail");
            assert_eq!(error.kind(), io::ErrorKind::AddrInUse);
        });
    }

    #[test]
    fn bound_socket_owns_the_port_for_both_families() {
        runtime().block_on(async {
            for _ in 0..50 {
                let socket = bind_dual_stack(0, 0).unwrap();
                let port = socket.local_addr().unwrap().port();
                assert_ne!(port, 0);

                // Nobody else can take the port on either family now.
                assert!(StdUdpSocket::bind(("0.0.0.0", port)).is_err());
                assert!(StdUdpSocket::bind(("::", port)).is_err());

                // IPv4 and IPv6 datagrams both arrive on it.
                let mut buf = [0u8; 8];
                for target in [format!("127.0.0.1:{port}"), format!("[::1]:{port}")] {
                    let sender = StdUdpSocket::bind(if target.starts_with('[') {
                        "[::1]:0"
                    } else {
                        "127.0.0.1:0"
                    })
                    .unwrap();
                    sender.send_to(b"ping", &target).unwrap();
                    let received = tokio::time::timeout(
                        Duration::from_secs(5),
                        socket.socket().recv_from(&mut buf),
                    )
                    .await
                    .expect("datagram did not arrive")
                    .unwrap();
                    assert_eq!(&buf[..received.0], b"ping");
                }
            }
        });
    }

    #[test]
    fn a_port_released_late_is_still_bound() {
        runtime().block_on(async {
            let holder = StdUdpSocket::bind("[::]:0").unwrap();
            let port = holder.local_addr().unwrap().port();
            tokio::spawn(async move {
                tokio::time::sleep(Duration::from_millis(60)).await;
                drop(holder);
            });
            let socket = bind_dual_stack_patiently(port, 0).await.unwrap();
            assert_eq!(socket.local_addr().unwrap().port(), port);
        });
    }

    #[test]
    fn explicit_free_port_is_bound() {
        runtime().block_on(async {
            let port = {
                let probe = StdUdpSocket::bind("0.0.0.0:0").unwrap();
                probe.local_addr().unwrap().port()
            };
            // Racy against the rest of the machine only in principle.
            if let Ok(socket) = bind_dual_stack(port, 0) {
                assert_eq!(socket.local_addr().unwrap().port(), port);
            }
        });
    }

    fn loopback_index() -> u32 {
        // SAFETY: the argument is a NUL-terminated string.
        unsafe { libc::if_nametoindex(c"lo0".as_ptr()) }
    }

    #[test]
    fn interface_binding_governs_both_address_families() {
        runtime().block_on(async {
            let socket = bind_dual_stack(0, loopback_index()).unwrap();
            // Loopback is still reachable ...
            let peer = StdUdpSocket::bind("127.0.0.1:0").unwrap();
            peer.set_read_timeout(Some(Duration::from_secs(5))).unwrap();
            let target = SocketAddr::new(
                Ipv4Addr::LOCALHOST.to_ipv6_mapped().into(),
                peer.local_addr().unwrap().port(),
            );
            socket.socket().send_to(b"in", target).await.unwrap();
            assert_eq!(peer.recv(&mut [0u8; 8]).unwrap(), 2);

            // ... but nothing that would leave through another interface.
            // Both sends fail before any packet exists (documentation addresses).
            for elsewhere in ["[::ffff:192.0.2.1]:9", "[2001:db8::1]:9"] {
                let target: SocketAddr = elsewhere.parse().unwrap();
                let error = socket.socket().send_to(b"out", target).await;
                assert!(error.is_err(), "{elsewhere} was routable from lo0");
            }
        });
    }

    #[test]
    fn binding_to_a_missing_interface_fails() {
        runtime().block_on(async {
            assert!(bind_dual_stack(0, 0x7fff_fff0).is_err());
        });
    }

    struct Failing;

    impl UdpRecv for Failing {
        type RecvManyBuf = ();

        async fn recv_from(&mut self, _: &mut PacketBufPool) -> io::Result<(Packet, SocketAddr)> {
            Err(io::ErrorKind::NetworkDown.into())
        }
    }

    #[test]
    fn a_receive_error_takes_the_transport_down() {
        runtime().block_on(async {
            let health = Arc::new(Health::default());
            let mut receiver = Watched {
                inner: Failing,
                health: Arc::clone(&health),
                generation: health.transport_bound(),
            };
            assert!(health.transport_up());
            let mut pool = PacketBufPool::new(1);
            assert!(receiver.recv_from(&mut pool).await.is_err());
            assert!(!health.transport_up());
            // The supervisor was woken.
            tokio::time::timeout(Duration::from_secs(1), health.woken())
                .await
                .expect("no wake-up");
        });
    }

    #[test]
    fn the_factory_tracks_whether_a_socket_exists() {
        runtime().block_on(async {
            let health = Arc::new(Health::default());
            let mut factory = DualStackUdpFactory {
                health: Arc::clone(&health),
            };
            let holder = StdUdpSocket::bind("0.0.0.0:0").unwrap();
            let taken = holder.local_addr().unwrap().port();
            let params = |port| UdpTransportFactoryParams { addr: None, port };

            let sockets = factory.bind(&params(0)).await.unwrap();
            assert!(health.transport_up());
            drop(sockets);
            assert!(factory.bind(&params(taken)).await.is_err());
            assert!(!health.transport_up());
        });
    }
}
