// SPDX-License-Identifier: MIT

//! Packet I/O on a macOS utun file descriptor.
//!
//! Every utun frame starts with a 4-byte address family in network byte
//! order. The header is stripped on read and prepended on write with
//! `readv`/`writev`, so payloads are never copied or shifted.

use std::io::{self, IoSlice, IoSliceMut};
use std::iter;
use std::os::fd::{AsRawFd, FromRawFd, OwnedFd, RawFd};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use crate::health::Health;
use crate::logger::Throttle;

use gotatun::packet::{Ip, Packet, PacketBufPool};
use gotatun::tun::{IpRecv, IpSend, MtuWatcher};
use tokio::io::Interest;
use tokio::io::unix::AsyncFd;
use tokio::sync::watch;

pub const AF_HEADER_LEN: usize = 4;
const IPV4_HEADER: [u8; AF_HEADER_LEN] = (libc::AF_INET as u32).to_be_bytes();
const IPV6_HEADER: [u8; AF_HEADER_LEN] = (libc::AF_INET6 as u32).to_be_bytes();
const MIN_IP_PACKET: usize = 20;
const READ_RETRY_DELAY: Duration = Duration::from_millis(100);

struct Shared {
    fd: AsyncFd<OwnedFd>,
    mtu: watch::Sender<u16>,
    health: Arc<Health>,
    /// A broken descriptor fails once per packet; the log hears of it rarely.
    write_errors: Throttle,
    read_errors: Throttle,
    read_failing: AtomicBool,
}

/// Write half: IP packets going into the utun (decrypted traffic).
pub struct UtunTx(Arc<Shared>);

/// Read half: IP packets coming out of the utun (traffic to encrypt).
pub struct UtunRx(Arc<Shared>);

/// Lets the engine change the MTU that GotaTun pads against.
#[derive(Clone)]
pub struct MtuHandle(Arc<Shared>);

impl MtuHandle {
    pub fn set(&self, mtu: u16) {
        self.0.mtu.send_replace(mtu);
    }
}

/// Duplicate `tun_fd` and register the copy with the current tokio runtime.
///
/// The caller keeps ownership of `tun_fd`. The duplicate shares its file
/// status flags, so the original becomes non-blocking too.
pub fn open(
    tun_fd: RawFd,
    mtu: u16,
    health: Arc<Health>,
) -> io::Result<(UtunTx, UtunRx, MtuHandle)> {
    // SAFETY: fcntl on an arbitrary integer is sound; a bad fd yields EBADF.
    let duplicate = unsafe { libc::fcntl(tun_fd, libc::F_DUPFD_CLOEXEC, 0) };
    if duplicate < 0 {
        return Err(io::Error::last_os_error());
    }
    // SAFETY: `duplicate` was just created and is owned by nobody else.
    let fd = unsafe { OwnedFd::from_raw_fd(duplicate) };

    // SAFETY: `fd` is open for the duration of both calls.
    let flags = unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_GETFL) };
    if flags < 0
        || unsafe { libc::fcntl(fd.as_raw_fd(), libc::F_SETFL, flags | libc::O_NONBLOCK) } < 0
    {
        return Err(io::Error::last_os_error());
    }

    match interface_name(fd.as_raw_fd()) {
        Some(name) => tracing::info!("packet I/O on {name}"),
        // Not fatal: the tests run on socketpairs. In the extension it means
        // the wrong descriptor was handed over.
        None => tracing::warn!("tun_fd {tun_fd} is not a utun control socket"),
    }

    // SAFETY: the AsyncFd owns `fd`, an open descriptor, for its whole life.
    let fd =
        unsafe { AsyncFd::register_with_interest(fd, Interest::READABLE | Interest::WRITABLE) }
            .map_err(io::Error::from)?;
    let shared = Arc::new(Shared {
        fd,
        mtu: watch::Sender::new(mtu),
        health,
        write_errors: Throttle::new(),
        read_errors: Throttle::new(),
        read_failing: AtomicBool::new(false),
    });
    Ok((
        UtunTx(Arc::clone(&shared)),
        UtunRx(Arc::clone(&shared)),
        MtuHandle(shared),
    ))
}

/// The interface name ("utun7") if `fd` is a utun control socket.
fn interface_name(fd: RawFd) -> Option<String> {
    // <sys/sys_domain.h> and <net/if_utun.h>.
    const SYSPROTO_CONTROL: libc::c_int = 2;
    const UTUN_OPT_IFNAME: libc::c_int = 2;

    let mut name = [0u8; libc::IFNAMSIZ];
    let mut len = name.len() as libc::socklen_t;
    // SAFETY: `name` is valid for `len` bytes and the kernel updates `len`.
    let status = unsafe {
        libc::getsockopt(
            fd,
            SYSPROTO_CONTROL,
            UTUN_OPT_IFNAME,
            name.as_mut_ptr().cast(),
            &mut len,
        )
    };
    if status != 0 {
        return None;
    }
    let name = &name[..(len as usize).min(name.len())];
    let name = name.split(|&b| b == 0).next()?;
    (!name.is_empty()).then(|| String::from_utf8_lossy(name).into_owned())
}

/// The utun header for an IP packet, chosen by its version nibble.
pub fn af_header(packet: &[u8]) -> Option<[u8; AF_HEADER_LEN]> {
    match packet.first()? >> 4 {
        4 => Some(IPV4_HEADER),
        6 => Some(IPV6_HEADER),
        _ => None,
    }
}

/// Whether a frame's utun header agrees with the packet that follows it.
fn frame_is_consistent(header: [u8; AF_HEADER_LEN], packet: &[u8]) -> bool {
    packet.len() >= MIN_IP_PACKET && af_header(packet) == Some(header)
}

fn read_frame(
    fd: RawFd,
    header: &mut [u8; AF_HEADER_LEN],
    payload: &mut [u8],
) -> io::Result<usize> {
    let mut iov = [IoSliceMut::new(header), IoSliceMut::new(payload)];
    // SAFETY: IoSliceMut is ABI-compatible with iovec and both buffers
    // outlive the call.
    let n = unsafe { libc::readv(fd, iov.as_mut_ptr().cast(), iov.len() as libc::c_int) };
    if n < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(n as usize)
    }
}

fn write_frame(fd: RawFd, header: &[u8; AF_HEADER_LEN], payload: &[u8]) -> io::Result<usize> {
    let iov = [IoSlice::new(header), IoSlice::new(payload)];
    // SAFETY: IoSlice is ABI-compatible with iovec and both buffers outlive
    // the call.
    let n = unsafe { libc::writev(fd, iov.as_ptr().cast(), iov.len() as libc::c_int) };
    if n < 0 {
        Err(io::Error::last_os_error())
    } else {
        Ok(n as usize)
    }
}

impl IpRecv for UtunRx {
    async fn recv<'a>(
        &'a mut self,
        pool: &mut PacketBufPool,
    ) -> io::Result<impl Iterator<Item = Packet<Ip>> + Send + 'a> {
        loop {
            let mut packet = pool.get();
            let mut header = [0u8; AF_HEADER_LEN];
            let read = self
                .0
                .fd
                .async_io(Interest::READABLE, |fd| {
                    read_frame(fd.as_raw_fd(), &mut header, &mut packet)
                })
                .await;

            let len = match read {
                Ok(len) if len > 0 => {
                    if self.0.read_failing.swap(false, Ordering::Relaxed) {
                        self.0.read_errors.reset();
                        tracing::info!("utun is readable again");
                    }
                    len
                }
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                // The interface is gone and will not come back on this
                // descriptor. Say so once, publish it, and stop reading:
                // the host has to tear the tunnel down.
                Ok(_) => return self.closed("end of file").await,
                Err(e) if e.raw_os_error() == Some(libc::ENXIO) => {
                    return self.closed("device not configured").await;
                }
                // GotaTun retries a failed recv at once and knows no fatal
                // tun error on macOS, so returning the error would spin.
                // Wait here instead; a transient failure heals by itself.
                Err(e) => {
                    self.0.read_failing.store(true, Ordering::Relaxed);
                    if let Some(unreported) = self.0.read_errors.pass() {
                        tracing::error!(
                            "utun read failed: {e}; no outbound traffic \
                             ({unreported} earlier failures not logged)"
                        );
                    }
                    drop(packet);
                    tokio::time::sleep(READ_RETRY_DELAY).await;
                    continue;
                }
            };

            let len = len.saturating_sub(AF_HEADER_LEN);
            packet.truncate(len);
            if !frame_is_consistent(header, &packet) {
                tracing::trace!("dropping malformed frame from utun ({len} bytes)");
                continue;
            }
            match packet.try_into_ip() {
                Ok(packet) => return Ok(iter::once(packet)),
                Err(_) => continue,
            }
        }
    }

    fn mtu(&self) -> MtuWatcher {
        self.0.mtu.subscribe().into()
    }
}

impl UtunRx {
    /// The terminal state of the read side; never returns.
    async fn closed<T>(&self, why: &str) -> T {
        self.0.health.set_tun_closed();
        tracing::error!("utun closed ({why}); the tunnel interface is gone");
        std::future::pending().await
    }
}

impl IpSend for UtunTx {
    async fn send(&mut self, packet: Packet<Ip>) -> io::Result<()> {
        let packet = packet.into_bytes();
        let Some(header) = af_header(&packet) else {
            return Ok(());
        };

        loop {
            let written = self
                .0
                .fd
                .async_io(Interest::WRITABLE, |fd| {
                    write_frame(fd.as_raw_fd(), &header, &packet)
                })
                .await;

            match written {
                Ok(_) => return Ok(()),
                Err(e) if e.kind() == io::ErrorKind::Interrupted => continue,
                // A full interface queue is ordinary packet loss.
                Err(e) if e.raw_os_error() == Some(libc::ENOBUFS) => return Ok(()),
                // Anything else also only costs this packet: the device must
                // survive, and the read side notices a dead interface.
                Err(e) => {
                    if let Some(unreported) = self.0.write_errors.pass() {
                        tracing::error!(
                            "utun write failed: {e}; dropping inbound packets \
                             ({unreported} earlier failures not logged)"
                        );
                    }
                    return Ok(());
                }
            }
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::os::fd::IntoRawFd;
    use std::os::unix::net::UnixDatagram;

    fn ipv4_packet(len: usize) -> Vec<u8> {
        let mut packet = vec![0u8; len];
        packet[0] = 0x45;
        packet[2..4].copy_from_slice(&(len as u16).to_be_bytes());
        packet[8] = 64;
        packet[9] = 17;
        packet[12..16].copy_from_slice(&[10, 0, 0, 1]);
        packet[16..20].copy_from_slice(&[10, 0, 0, 2]);
        for (i, byte) in packet.iter_mut().enumerate().skip(20) {
            *byte = i as u8;
        }
        packet
    }

    fn ipv6_packet(payload: usize) -> Vec<u8> {
        let mut packet = vec![0u8; 40 + payload];
        packet[0] = 0x60;
        packet[4..6].copy_from_slice(&(payload as u16).to_be_bytes());
        packet[6] = 17;
        packet[7] = 64;
        packet[23] = 1;
        packet[39] = 2;
        packet
    }

    fn framed(header: [u8; 4], packet: &[u8]) -> Vec<u8> {
        [&header[..], packet].concat()
    }

    /// A datagram socketpair stands in for a utun: one frame per read/write.
    fn fake_utun() -> (UtunTx, UtunRx, UnixDatagram) {
        let (tx, rx, theirs, _) = fake_utun_with_health();
        (tx, rx, theirs)
    }

    fn fake_utun_with_health() -> (UtunTx, UtunRx, UnixDatagram, Arc<Health>) {
        let health = Arc::new(Health::default());
        let (ours, theirs) = UnixDatagram::pair().unwrap();
        theirs
            .set_read_timeout(Some(Duration::from_secs(5)))
            .unwrap();
        let fd = ours.into_raw_fd();
        let (tx, rx, _) = open(fd, 1420, Arc::clone(&health)).unwrap();
        // The engine works on its own duplicate.
        unsafe { libc::close(fd) };
        (tx, rx, theirs, health)
    }

    fn runtime() -> tokio::runtime::Runtime {
        tokio::runtime::Builder::new_current_thread()
            .enable_all()
            .build()
            .unwrap()
    }

    async fn recv_one(rx: &mut UtunRx, pool: &mut PacketBufPool) -> Vec<u8> {
        let packet = tokio::time::timeout(Duration::from_secs(5), rx.recv(pool))
            .await
            .expect("timed out")
            .unwrap()
            .next()
            .unwrap();
        packet.into_bytes().to_vec()
    }

    #[test]
    fn header_follows_ip_version() {
        assert_eq!(af_header(&[0x45]), Some([0, 0, 0, 2]));
        assert_eq!(af_header(&[0x60]), Some([0, 0, 0, 30]));
        assert_eq!(af_header(&[0x00]), None);
        assert_eq!(af_header(&[]), None);
    }

    #[test]
    fn read_strips_header() {
        runtime().block_on(async {
            let (_tx, mut rx, peer) = fake_utun();
            let mut pool = PacketBufPool::new(4);

            let v4 = ipv4_packet(1400);
            peer.send(&framed(IPV4_HEADER, &v4)).unwrap();
            assert_eq!(recv_one(&mut rx, &mut pool).await, v4);

            let v6 = ipv6_packet(100);
            peer.send(&framed(IPV6_HEADER, &v6)).unwrap();
            assert_eq!(recv_one(&mut rx, &mut pool).await, v6);
        });
    }

    #[test]
    fn read_skips_malformed_frames() {
        runtime().block_on(async {
            let (_tx, mut rx, peer) = fake_utun();
            let mut pool = PacketBufPool::new(4);
            let good = ipv4_packet(64);

            // Header only, runt, family/version mismatch both ways, bad version.
            peer.send(&IPV4_HEADER).unwrap();
            peer.send(&framed(IPV4_HEADER, &[0x45, 0, 0])).unwrap();
            peer.send(&framed(IPV6_HEADER, &good)).unwrap();
            peer.send(&framed(IPV4_HEADER, &ipv6_packet(8))).unwrap();
            let mut bad_version = good.clone();
            bad_version[0] = 0x75;
            peer.send(&framed(IPV4_HEADER, &bad_version)).unwrap();
            peer.send(&framed([0, 0, 0, 7], &good)).unwrap();

            peer.send(&framed(IPV4_HEADER, &good)).unwrap();
            assert_eq!(recv_one(&mut rx, &mut pool).await, good);
        });
    }

    #[test]
    fn write_prepends_header() {
        runtime().block_on(async {
            let (mut tx, _rx, peer) = fake_utun();
            let mut buf = [0u8; 4096];

            for (header, packet) in [
                (IPV4_HEADER, ipv4_packet(1400)),
                (IPV6_HEADER, ipv6_packet(321)),
            ] {
                let ip = Packet::copy_from(&packet[..]).try_into_ip().unwrap();
                tx.send(ip).await.unwrap();
                let n = peer.recv(&mut buf).unwrap();
                assert_eq!(&buf[..n], framed(header, &packet));
            }
        });
    }

    #[test]
    fn write_drops_non_ip_packets() {
        runtime().block_on(async {
            let (mut tx, _rx, peer) = fake_utun();
            let mut junk = ipv4_packet(40);
            junk[0] = 0x15;
            let ip = Packet::copy_from(&junk[..]).try_into_ip().unwrap();
            tx.send(ip).await.unwrap();

            let good = ipv4_packet(40);
            let ip = Packet::copy_from(&good[..]).try_into_ip().unwrap();
            tx.send(ip).await.unwrap();

            // Only the valid packet arrives.
            let mut buf = [0u8; 256];
            let n = peer.recv(&mut buf).unwrap();
            assert_eq!(&buf[..n], framed(IPV4_HEADER, &good));
        });
    }

    #[test]
    fn write_survives_a_closed_peer() {
        runtime().block_on(async {
            let (mut tx, _rx, peer) = fake_utun();
            drop(peer);
            for _ in 0..3 {
                let ip = Packet::copy_from(&ipv4_packet(40)[..])
                    .try_into_ip()
                    .unwrap();
                tx.send(ip).await.unwrap();
            }
        });
    }

    #[test]
    fn end_of_file_is_terminal_and_published() {
        runtime().block_on(async {
            // A stream socket whose peer is gone reads as end of file, which
            // a datagram socketpair never does.
            let (ours, theirs) = std::os::unix::net::UnixStream::pair().unwrap();
            let health = Arc::new(Health::default());
            let (_tx, mut rx, _) = open(ours.as_raw_fd(), 1420, Arc::clone(&health)).unwrap();
            assert!(!health.tun_closed());
            drop(theirs);
            let mut pool = PacketBufPool::new(1);
            // Neither an error nor a busy loop: the reader stops for good.
            let outcome =
                tokio::time::timeout(Duration::from_millis(300), rx.recv(&mut pool)).await;
            assert!(outcome.is_err());
            assert!(health.tun_closed());
        });
    }

    #[test]
    fn other_read_errors_are_retried() {
        runtime().block_on(async {
            let (_tx, mut rx, peer, health) = fake_utun_with_health();
            // Reads on the socketpair now fail once with ECONNRESET.
            drop(peer);
            let mut pool = PacketBufPool::new(1);
            let outcome =
                tokio::time::timeout(Duration::from_millis(300), rx.recv(&mut pool)).await;
            assert!(outcome.is_err());
            assert!(!health.tun_closed());
        });
    }

    #[test]
    fn open_rejects_a_bad_fd() {
        runtime().block_on(async {
            assert!(open(-1, 1420, Arc::default()).is_err());
            // Far above any descriptor this process has open.
            assert!(open(1_000_000, 1420, Arc::default()).is_err());
        });
    }

    #[test]
    fn mtu_can_change() {
        runtime().block_on(async {
            let (ours, _theirs) = UnixDatagram::pair().unwrap();
            let (_tx, rx, handle) = open(ours.as_raw_fd(), 1420, Arc::default()).unwrap();
            let mut watcher = rx.mtu();
            assert_eq!(watcher.get(), 1420);
            handle.set(1300);
            assert_eq!(watcher.get(), 1300);
        });
    }
}
