// SPDX-License-Identifier: MIT

//! One running WireGuard device, the runtime that drives it, and the
//! supervisor that keeps its UDP transport alive.

use std::collections::HashMap;
use std::future::Future;
use std::os::fd::RawFd;
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use gotatun::device::configure::PeerStats;
use gotatun::device::{Device, Peer};
use gotatun::noise::PresharedKey;
use gotatun::x25519::PublicKey;
use serde_json::json;
use tokio::runtime::Runtime;
use tokio::sync::watch;
use tokio::task::{AbortHandle, JoinHandle};

use crate::config::{self, EngineConfig, PeerConfig};
use crate::health::Health;
use crate::logger;
use crate::udp::DualStackUdpFactory;
use crate::utun::{self, UtunRx, UtunTx};

type WgDevice = Device<(DualStackUdpFactory, UtunTx, UtunRx)>;

/// How long an FFI call waits for its operation, so that it cannot hang its
/// caller. The operation itself is never cut short.
const OP_TIMEOUT: Duration = Duration::from_secs(15);
/// How long a proactively started handshake is waited on before giving up.
/// WireGuard's own timers keep retrying after that.
const HANDSHAKE_WAIT: Duration = Duration::from_secs(10);
const STOP_TIMEOUT: Duration = Duration::from_secs(5);
const RUNTIME_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(3);
/// Delay before the supervisor retries a failed bind: doubles from the
/// first value up to the second.
const RETRY_MIN: Duration = Duration::from_millis(250);
const RETRY_MAX: Duration = Duration::from_secs(5);
/// How often the supervisor looks at the peers when nobody asks for
/// statistics. A handshake stays visible in GotaTun for 180 s, so none is
/// missed.
const SAMPLE_INTERVAL: Duration = Duration::from_secs(10);
/// Sending within this long, without a session, counts as a handshake being
/// attempted: initiations go out every 5 s, and samples are up to
/// `SAMPLE_INTERVAL` late.
const PENDING_WINDOW: Duration = Duration::from_secs(15);

const STOPPED: &str = "engine has stopped";
const STILL_RUNNING: &str =
    "timed out waiting for the WireGuard device; the operation is still being carried out";
const PANICKED: &str = "internal error (panic) in the engine";

pub struct Engine {
    /// Serializes every call on the handle; `None` once stopped.
    inner: Mutex<Option<Running>>,
}

struct Running {
    runtime: Runtime,
    shared: Arc<Shared>,
    supervisor: JoinHandle<()>,
    op_timeout: Duration,
    /// Operations whose caller stopped waiting; aborted on stop.
    overdue: Vec<AbortHandle>,
}

/// What operations, handshake tasks and the supervisor all work on.
struct Shared {
    device: WgDevice,
    health: Arc<Health>,
    /// The MTU that GotaTun pads against.
    mtu: watch::Sender<u16>,
    /// Held for the whole of every operation, so they never interleave.
    control: tokio::sync::Mutex<Control>,
}

struct Control {
    /// The configuration last applied. Reconfiguration diffs against this,
    /// not against live device state: a peer's live endpoint roams, and
    /// re-sending an unchanged configured endpoint must not undo that.
    applied: Applied,
    suspended: bool,
    /// Detached "handshake now" tasks.
    handshakes: Vec<JoinHandle<()>>,
    tracks: HashMap<PublicKey, PeerTrack>,
}

/// What reconfiguration and the supervisor need of an `EngineConfig`. The
/// private key is not kept: its public half is enough to notice a change.
/// Pre-shared keys stay with their peers, to be compared.
struct Applied {
    public_key: PublicKey,
    listen_port: u16,
    mtu: u16,
    bind_interface: u32,
    peers: Vec<PeerConfig>,
}

impl From<EngineConfig> for Applied {
    /// Drops, and so wipes, the private key.
    fn from(config: EngineConfig) -> Self {
        Self {
            public_key: config.public_key(),
            listen_port: config.listen_port,
            mtu: config.mtu,
            bind_interface: config.bind_interface,
            peers: config.peers,
        }
    }
}

/// What the engine remembers about a peer between looks at the device,
/// because GotaTun forgets a handshake when it drops the session.
#[derive(Default)]
struct PeerTrack {
    last_handshake: Option<Instant>,
    tx_bytes: usize,
    last_tx: Option<Instant>,
}

impl PeerTrack {
    fn observe(&mut self, now: Instant, session_age: Option<Duration>, tx_bytes: usize) {
        if let Some(age) = session_age {
            self.last_handshake = now.checked_sub(age);
        }
        if tx_bytes != self.tx_bytes {
            self.tx_bytes = tx_bytes;
            self.last_tx = Some(now);
        }
    }

    fn handshake_age(&self, now: Instant) -> Option<Duration> {
        self.last_handshake.map(|at| now.duration_since(at))
    }

    /// Without a session, everything sent is a handshake message.
    fn handshake_pending(&self, now: Instant, has_session: bool) -> bool {
        !has_session
            && self
                .last_tx
                .is_some_and(|at| now.duration_since(at) < PENDING_WINDOW)
    }
}

impl Engine {
    pub fn start(config_json: &str, tun_fd: RawFd) -> Result<Self, String> {
        let config = config::parse(config_json)?;

        if tun_fd < 0 {
            return Err(format!("tun_fd {tun_fd} is not a file descriptor"));
        }

        let runtime = tokio::runtime::Builder::new_multi_thread()
            .worker_threads(2)
            .thread_name(logger::ENGINE_THREAD)
            .enable_io()
            .enable_time()
            .build()
            .map_err(|e| format!("failed to start the engine runtime: {e}"))?;

        let health = Arc::new(Health::default());
        health.set_bind_interface(config.bind_interface);

        let built = runtime.block_on(async {
            // Registers the fd with this runtime, so it must run inside it.
            let (tun_tx, tun_rx, mtu) = utun::open(tun_fd, config.mtu, Arc::clone(&health))
                .map_err(|e| format!("tun_fd {tun_fd} cannot be used: {e}"))?;

            let device = gotatun::device::build()
                .with_udp(DualStackUdpFactory {
                    health: Arc::clone(&health),
                })
                .with_ip_pair(tun_tx, tun_rx)
                .with_private_key(config.private_key.clone())
                .with_listen_port(config.listen_port)
                .with_peers(config.peers.iter().map(to_peer))
                .build();
            match tokio::time::timeout(OP_TIMEOUT, device).await {
                Ok(Ok(device)) => Ok((device, mtu)),
                Ok(Err(e)) => Err(format!("failed to start the WireGuard device: {e}")),
                Err(_) => Err("timed out starting the WireGuard device".to_string()),
            }
        });
        let (device, mtu) = match built {
            Ok(built) => built,
            Err(e) => {
                runtime.shutdown_timeout(RUNTIME_SHUTDOWN_TIMEOUT);
                return Err(e);
            }
        };

        tracing::info!(
            peers = config.peers.len(),
            mtu = config.mtu,
            "WireGuard device started"
        );

        let shared = Arc::new(Shared {
            device,
            health,
            mtu,
            control: tokio::sync::Mutex::new(Control {
                applied: config.into(),
                suspended: false,
                handshakes: Vec::new(),
                tracks: HashMap::new(),
            }),
        });
        let supervisor = runtime.spawn(supervise(Arc::clone(&shared)));
        let engine = Self {
            inner: Mutex::new(Some(Running {
                runtime,
                shared,
                supervisor,
                op_timeout: OP_TIMEOUT,
                overdue: Vec::new(),
            })),
        };
        engine.run(async |shared| {
            let mut control = shared.control.lock().await;
            shared.start_handshakes(&mut control, None);
            Ok(())
        })?;
        Ok(engine)
    }

    /// `Ok(Some(why))` when the document was taken but is not in full
    /// effect yet: the UDP socket could not be opened (the engine keeps
    /// retrying), or the device was busy (the operation goes on regardless).
    pub fn reconfigure(&self, config_json: &str) -> Result<Option<String>, String> {
        let config = config::parse(config_json)?;
        match self.run(async move |shared| shared.reconfigure(config).await) {
            Err(e) if e == STILL_RUNNING => Ok(Some(e)),
            outcome => outcome,
        }
    }

    /// `None` once the engine has stopped.
    pub fn stats_json(&self) -> Option<String> {
        self.run(async |shared| Ok(shared.stats_json().await)).ok()
    }

    pub fn rebind(&self) -> Result<(), String> {
        self.run(async |shared| {
            let mut control = shared.control.lock().await;
            // A suspended device has no sockets; resume binds fresh ones.
            if control.suspended {
                return Ok(());
            }
            shared.reconnect(&mut control).await.map_err(|e| {
                shared.health.wake_supervisor();
                format!("failed to rebind: {e}; retrying in the background")
            })?;
            tracing::info!("UDP sockets rebound");
            Ok(())
        })
    }

    pub fn suspend(&self) -> Result<(), String> {
        self.run(async |shared| {
            let mut control = shared.control.lock().await;
            control.abort_handshakes();
            // Resuming drops the sessions; note their handshakes first.
            shared.sample(&mut control).await;
            shared.device.suspend().await;
            shared.health.transport_closed();
            control.suspended = true;
            Ok(())
        })
    }

    pub fn resume(&self) -> Result<(), String> {
        self.run(async |shared| {
            let mut control = shared.control.lock().await;
            if !control.suspended {
                // Already resumed; the answer is still whether a socket exists.
                let missing = !control.applied.peers.is_empty() && !shared.health.transport_up();
                return if missing {
                    Err("no UDP socket yet; retrying in the background".to_string())
                } else {
                    Ok(())
                };
            }
            // GotaTun leaves the suspended state even when binding fails,
            // and from here on the supervisor retries.
            control.suspended = false;
            shared.bring_up(&mut control).await.map_err(|e| {
                shared.health.wake_supervisor();
                format!("failed to resume: {e}; retrying in the background")
            })
        })
    }

    /// Stop the device and the runtime. Later calls see a stopped engine.
    pub fn stop(&self) {
        let Some(running) = self.lock().take() else {
            return;
        };
        let Running {
            runtime,
            mut shared,
            supervisor,
            overdue,
            ..
        } = running;

        runtime.block_on(async {
            supervisor.abort();
            let _ = supervisor.await;
            for operation in overdue {
                operation.abort();
            }
            // An aborted operation lets go of the lock at its next poll.
            if let Ok(mut control) = tokio::time::timeout(STOP_TIMEOUT, shared.control.lock()).await
            {
                for task in control.handshakes.drain(..) {
                    task.abort();
                    let _ = task.await;
                }
            }

            // Every task that held the shared state is gone or going.
            let deadline = Instant::now() + STOP_TIMEOUT;
            let stop = loop {
                match Arc::try_unwrap(shared) {
                    Ok(shared) => break tokio::time::timeout(STOP_TIMEOUT, shared.device.stop()),
                    Err(still_shared) if Instant::now() < deadline => {
                        shared = still_shared;
                        tokio::time::sleep(Duration::from_millis(5)).await;
                    }
                    Err(still_shared) => {
                        // Suspending stops the same tasks.
                        tracing::warn!("an operation is still running; suspending instead");
                        // Waits for the device lock, which that operation may hold.
                        if tokio::time::timeout(STOP_TIMEOUT, still_shared.device.suspend())
                            .await
                            .is_err()
                        {
                            tracing::warn!("timed out suspending the WireGuard device");
                        }
                        return;
                    }
                }
            };
            if stop.await.is_err() {
                tracing::warn!("timed out stopping the WireGuard device");
            }
        });
        // Dropping the last tasks drops the utun handles, which closes our
        // duplicate of the descriptor.
        runtime.shutdown_timeout(RUNTIME_SHUTDOWN_TIMEOUT);
        tracing::info!("WireGuard device stopped");
    }

    fn lock(&self) -> MutexGuard<'_, Option<Running>> {
        // A panic in one call must not take every later call down with it.
        self.inner.lock().unwrap_or_else(|e| e.into_inner())
    }

    /// Run one operation on the engine runtime and wait for it.
    ///
    /// The operation is a task of its own: a caller that gives up after
    /// `op_timeout` leaves it running, so the device and the record of what
    /// was applied to it can never disagree.
    fn run<T, F>(&self, operation: impl FnOnce(Arc<Shared>) -> F) -> Result<T, String>
    where
        T: Send + 'static,
        F: Future<Output = Result<T, String>> + Send + 'static,
    {
        let mut guard = self.lock();
        let running = guard.as_mut().ok_or(STOPPED)?;
        let task = running
            .runtime
            .spawn(operation(Arc::clone(&running.shared)));
        running.wait(task)
    }
}

impl Running {
    /// The waiting half of [`Engine::run`]. Generic over the result only, so
    /// the operations share the compiled code instead of each getting a copy.
    fn wait<T>(&mut self, task: JoinHandle<Result<T, String>>) -> Result<T, String> {
        let abort = task.abort_handle();
        let timeout = self.op_timeout;
        let outcome = self
            .runtime
            .block_on(async { tokio::time::timeout(timeout, task).await });
        self.overdue.retain(|operation| !operation.is_finished());
        match outcome {
            Ok(Ok(result)) => result,
            Ok(Err(_)) => Err(PANICKED.to_string()),
            Err(_) => {
                self.overdue.push(abort);
                Err(STILL_RUNNING.to_string())
            }
        }
    }
}

impl Drop for Engine {
    fn drop(&mut self) {
        self.stop();
    }
}

/// Keeps the engine working without being asked: rebinds the UDP socket when
/// it is lost, and notes handshakes before GotaTun forgets them.
async fn supervise(shared: Arc<Shared>) {
    let mut delay = None;
    let mut outage_logged = false;
    let mut panics = logger::engine_panics();
    let mut rebuilt: Option<Instant> = None;
    let mut rebuild_delay = RETRY_MIN;
    loop {
        tokio::select! {
            () = shared.health.woken() => {}
            () = logger::engine_panicked() => {}
            () = tokio::time::sleep(delay.unwrap_or(SAMPLE_INTERVAL)) => {}
        }
        logger::flush_repeats();

        let mut control = shared.control.lock().await;
        shared.sample(&mut control).await;

        // A panic on a runtime thread may have ended one of GotaTun's tasks;
        // rebuilding the connection restarts them all.
        let panics_now = logger::engine_panics();
        let task_lost = panics_now != panics;
        panics = panics_now;
        if task_lost {
            // A task that dies again right after a rebuild must not turn
            // into a stream of reconnects and handshakes.
            let again = rebuilt.is_some_and(|at| at.elapsed() < RETRY_MAX * 4);
            rebuild_delay = if again {
                (rebuild_delay * 2).min(RETRY_MAX)
            } else {
                RETRY_MIN
            };
            tracing::warn!("a task panicked; rebuilding the connection in {rebuild_delay:?}");
            drop(control);
            tokio::time::sleep(rebuild_delay).await;
            control = shared.control.lock().await;
            rebuilt = Some(Instant::now());
        }

        let wanted = !control.suspended && !control.applied.peers.is_empty();
        if !wanted || (shared.health.transport_up() && !task_lost) {
            delay = None;
            outage_logged = false;
            continue;
        }
        match shared.reconnect(&mut control).await {
            Ok(()) => {
                tracing::info!("UDP transport restored");
                delay = None;
                outage_logged = false;
            }
            Err(e) => {
                if !outage_logged {
                    let port = control.applied.listen_port;
                    tracing::error!(
                        "no UDP transport (listen port {port}): {e}; retrying until it works"
                    );
                    outage_logged = true;
                }
                delay = Some(delay.map_or(RETRY_MIN, |d: Duration| (d * 2).min(RETRY_MAX)));
            }
        }
    }
}

impl Control {
    fn abort_handshakes(&mut self) {
        for task in self.handshakes.drain(..) {
            task.abort();
        }
    }
}

impl Shared {
    /// Ask peers for a handshake without waiting for the outcome: the given
    /// ones, or all of them.
    ///
    /// GotaTun's `force_handshake` resolves only when the handshake completes,
    /// which for an unreachable peer is never, so it runs detached and bounded.
    fn start_handshakes(self: &Arc<Self>, control: &mut Control, only: Option<&[PublicKey]>) {
        control.handshakes.retain(|task| !task.is_finished());
        if control.suspended || !self.health.transport_up() {
            return;
        }
        for peer in &control.applied.peers {
            let wanted = only.is_none_or(|keys| keys.contains(&peer.public_key));
            if !wanted || peer.endpoint.is_none() {
                continue;
            }
            let shared = Arc::clone(self);
            let public_key = peer.public_key;
            control.handshakes.push(tokio::spawn(async move {
                let handshake = shared.device.force_handshake(&public_key);
                match tokio::time::timeout(HANDSHAKE_WAIT, handshake).await {
                    Ok(Ok(())) => {}
                    Ok(Err(e)) => tracing::debug!("could not start a handshake: {e}"),
                    Err(_) => tracing::debug!("no handshake response yet; timers keep retrying"),
                }
            }));
        }
    }

    /// Bind sockets on a device that has none and start handshaking.
    ///
    /// A failure is the caller's to hand to the supervisor: the supervisor
    /// itself must not wake itself, or its retry delay would never pass.
    ///
    /// GotaTun rebinds the port the device last had. If that was an ephemeral
    /// one and somebody took it meanwhile (for instance during sleep), any
    /// other port will do.
    async fn bring_up(self: &Arc<Self>, control: &mut Control) -> Result<(), String> {
        let mut bound = self.device.resume().await.map_err(|e| e.to_string());
        if let Err(e) = &bound
            && control.applied.listen_port == 0
            && !control.applied.peers.is_empty()
        {
            tracing::warn!("previous UDP port is gone ({e}); taking a new one");
            // Keeps the first error: when the device is already on "any
            // port", this call changes nothing and reports success.
            if self.device.set_listen_port(0).await.is_ok() && self.health.transport_up() {
                bound = Ok(());
            }
        }
        bound?;
        self.start_handshakes(control, None);
        Ok(())
    }

    /// Close the UDP sockets, bind new ones and drop every session so that
    /// each peer handshakes again from the new network path.
    async fn reconnect(self: &Arc<Self>, control: &mut Control) -> Result<(), String> {
        control.abort_handshakes();
        // The sessions are about to go; note their handshakes first.
        self.sample(control).await;
        self.device.suspend().await;
        self.health.transport_closed();
        self.bring_up(control).await
    }

    /// As `Engine::reconfigure`; an `Err` leaves the device as it was.
    async fn reconfigure(self: &Arc<Self>, new: EngineConfig) -> Result<Option<String>, String> {
        let mut control = self.control.lock().await;
        let control = &mut *control;
        // A new private key drops the sessions; note their handshakes first.
        self.sample(control).await;

        let interface_changed = new.bind_interface != control.applied.bind_interface;
        self.health.set_bind_interface(new.bind_interface);

        // The port goes first and alone: it is the step that can fail
        // (address in use), and failing here leaves everything else untouched.
        if new.listen_port != control.applied.listen_port {
            let port = new.listen_port;
            if let Err(e) = self.device.set_listen_port(port).await {
                // GotaTun closed the old socket before the bind failed.
                let previous = control.applied.listen_port;
                self.health
                    .set_bind_interface(control.applied.bind_interface);
                if self.device.set_listen_port(previous).await.is_err() {
                    tracing::error!("could not restore the previous listen port yet");
                    self.health.wake_supervisor();
                }
                return Err(format!("failed to listen on port {port}: {e}"));
            }
            control.applied.listen_port = port;
        }

        let old_peers: HashMap<PublicKey, &PeerConfig> = control
            .applied
            .peers
            .iter()
            .map(|p| (p.public_key, p))
            .collect();
        let key_changed = new.public_key() != control.applied.public_key;
        let mut removed: Vec<PublicKey> = old_peers.keys().copied().collect();
        removed.retain(|key| !new.peers.iter().any(|p| p.public_key == *key));
        // Peers that are new or whose configured endpoint moved.
        let mut to_handshake = Vec::new();
        let mut changed = removed.len();

        let private_key = key_changed.then(|| new.private_key.clone());
        // One write section, so packets never see a half-applied peer set.
        let written = self
            .device
            .write(async |dev| {
                if let Some(private_key) = private_key {
                    dev.set_private_key(private_key).await;
                }
                for public_key in &removed {
                    dev.remove_peer(public_key).await;
                }
                for peer in &new.peers {
                    let Some(old) = old_peers.get(&peer.public_key) else {
                        dev.add_peer(to_peer(peer));
                        to_handshake.push(peer.public_key);
                        changed += 1;
                        continue;
                    };
                    let endpoint = peer.endpoint != old.endpoint;
                    let keepalive = peer.keepalive != old.keepalive;
                    let preshared_key = peer.preshared_key != old.preshared_key;
                    let allowed_ips = peer.allowed_ips != old.allowed_ips;
                    if !(endpoint || keepalive || preshared_key || allowed_ips) {
                        continue;
                    }
                    // Only what changed is touched; the session survives.
                    dev.modify_peer(&peer.public_key, |p| {
                        if endpoint {
                            p.set_endpoint(peer.endpoint);
                        }
                        if keepalive {
                            p.set_keepalive(peer.keepalive);
                        }
                        if preshared_key {
                            p.set_preshared_key(to_psk(peer));
                        }
                        if allowed_ips {
                            p.clear_allowed_ips();
                            p.add_allowed_ips(peer.allowed_ips.iter().copied());
                        }
                    })
                    .await;
                    if endpoint && peer.endpoint.is_some() {
                        to_handshake.push(peer.public_key);
                    }
                    changed += 1;
                }
            })
            .await;

        if new.mtu != control.applied.mtu {
            self.mtu.send_replace(new.mtu);
        }
        for public_key in &removed {
            control.tracks.remove(public_key);
        }
        // The device now holds the new peer set whether or not the sockets
        // came back, so this is the baseline for the next diff either way.
        control.applied = new.into();

        if let Err(e) = written {
            // A key change rebinds the sockets, and that bind failed.
            self.health.wake_supervisor();
            return Ok(Some(format!(
                "configuration applied, but the UDP socket could not be reopened: {e}; \
                 retrying in the background"
            )));
        }

        tracing::info!(
            peers = control.applied.peers.len(),
            changed,
            key_changed,
            "configuration applied"
        );

        if control.suspended {
            return Ok(None);
        }
        // A new interface needs a new socket. So does the first peer:
        // adding it does not make GotaTun open one.
        if interface_changed || (!self.health.transport_up() && !control.applied.peers.is_empty()) {
            return Ok(self.reconnect(control).await.err().map(|e| {
                self.health.wake_supervisor();
                format!(
                    "configuration applied, but the UDP socket could not be bound: {e}; \
                     retrying in the background"
                )
            }));
        }
        // A new private key dropped every session.
        self.start_handshakes(control, (!key_changed).then_some(&to_handshake));
        Ok(None)
    }

    /// Read the device and note what must outlive GotaTun's own memory.
    async fn sample(&self, control: &mut Control) -> (u16, Vec<PeerStats>) {
        let (listen_port, peers) = self
            .device
            .read(async |dev| (dev.listen_port(), dev.peers().await))
            .await;
        let now = Instant::now();
        for peer in &peers {
            control
                .tracks
                .entry(peer.peer.public_key)
                .or_default()
                .observe(now, peer.stats.last_handshake, peer.stats.tx_bytes);
        }
        (listen_port, peers)
    }

    async fn stats_json(&self) -> String {
        let mut control = self.control.lock().await;
        let (listen_port, mut peers) = self.sample(&mut control).await;
        let now = Instant::now();

        // GotaTun keeps peers in a hash map; report them in config order.
        let order: HashMap<PublicKey, usize> = (control.applied.peers.iter())
            .enumerate()
            .map(|(position, peer)| (peer.public_key, position))
            .collect();
        peers.sort_by_key(|p| order.get(&p.peer.public_key).copied().unwrap_or(usize::MAX));

        let peers: Vec<_> = peers
            .iter()
            .map(|p| {
                let has_session = p.stats.last_handshake.is_some();
                let track = control.tracks.get(&p.peer.public_key);
                let age = track.and_then(|t| t.handshake_age(now));
                let pending = track.is_some_and(|t| t.handshake_pending(now, has_session));
                json!({
                    "public_key": config::encode_key(p.peer.public_key.as_bytes()),
                    "endpoint": p.peer.endpoint.map(|addr| addr.to_string()),
                    "last_handshake_age_secs": age.map(|age| age.as_secs()),
                    "has_session": has_session,
                    "handshake_pending": pending,
                    "rx_bytes": p.stats.rx_bytes,
                    "tx_bytes": p.stats.tx_bytes,
                })
            })
            .collect();
        json!({
            "listen_port": listen_port,
            "transport_up": self.health.transport_up(),
            "tun_closed": self.health.tun_closed(),
            "peers": peers,
        })
        .to_string()
    }
}

fn to_psk(peer: &PeerConfig) -> Option<PresharedKey> {
    peer.preshared_key
        .as_ref()
        .map(|key| PresharedKey::copy_from(key))
}

fn to_peer(config: &PeerConfig) -> Peer {
    let mut peer =
        Peer::new(config.public_key).with_allowed_ips(config.allowed_ips.iter().copied());
    peer.endpoint = config.endpoint;
    peer.keepalive = config.keepalive;
    peer.preshared_key = to_psk(config);
    peer
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::net::UdpSocket;
    use std::os::fd::AsRawFd;
    use std::os::unix::net::UnixDatagram;

    use gotatun::x25519::StaticSecret;

    const INITIATION: u8 = 1;

    fn key() -> (String, String) {
        let secret = StaticSecret::random();
        (
            config::encode_key(&secret.to_bytes()),
            config::encode_key(PublicKey::from(&secret).as_bytes()),
        )
    }

    /// An engine whose only peer is a plain socket that never answers.
    struct Lonely {
        engine: Engine,
        private_key: String,
        peer_key: String,
        peer: UdpSocket,
        _utun: UnixDatagram,
    }

    impl Lonely {
        fn start() -> Self {
            let (private_key, _) = key();
            let (_, peer_key) = key();
            let peer = UdpSocket::bind("127.0.0.1:0").unwrap();
            peer.set_read_timeout(Some(Duration::from_millis(100)))
                .unwrap();
            let (utun, engine_end) = UnixDatagram::pair().unwrap();
            let mut lonely = Self {
                // Replaced right below; `config` needs the other fields.
                engine: Engine {
                    inner: Mutex::new(None),
                },
                private_key,
                peer_key,
                peer,
                _utun: utun,
            };
            lonely.engine =
                Engine::start(&lonely.config(&[]).to_string(), engine_end.as_raw_fd()).unwrap();
            lonely
        }

        fn config(&self, extra_peers: &[&str]) -> serde_json::Value {
            let mut peers = vec![json!({
                "public_key": self.peer_key,
                "endpoint": self.peer.local_addr().unwrap().to_string(),
                "allowed_ips": ["10.99.0.2/32"],
            })];
            for public_key in extra_peers {
                peers.push(json!({"public_key": public_key, "allowed_ips": ["10.99.0.3/32"]}));
            }
            json!({"private_key": self.private_key, "peers": peers})
        }

        fn shared(&self) -> Arc<Shared> {
            Arc::clone(&self.engine.lock().as_ref().unwrap().shared)
        }

        fn stats(&self) -> serde_json::Value {
            serde_json::from_str(&self.engine.stats_json().unwrap()).unwrap()
        }

        /// Handshake initiations reaching the peer socket within `window`.
        fn initiations(&self, window: Duration) -> usize {
            let end = Instant::now() + window;
            let mut seen = 0;
            let mut buf = [0u8; 256];
            while Instant::now() < end {
                if let Ok((148, _)) = self.peer.recv_from(&mut buf)
                    && buf[0] == INITIATION
                {
                    seen += 1;
                }
            }
            seen
        }

        fn wait_for_initiation(&self, what: &str) {
            assert!(
                self.initiations_until_first(Duration::from_secs(10)),
                "no handshake initiation {what}"
            );
        }

        fn initiations_until_first(&self, patience: Duration) -> bool {
            let end = Instant::now() + patience;
            while Instant::now() < end {
                if self.initiations(Duration::from_millis(100)) > 0 {
                    return true;
                }
            }
            false
        }
    }

    #[test]
    fn a_socket_that_stops_receiving_is_replaced() {
        let lonely = Lonely::start();
        lonely.wait_for_initiation("on start");
        let port = lonely.stats()["listen_port"].clone();
        assert_eq!(lonely.stats()["transport_up"], true);
        // Drain the retries already in flight.
        while lonely.initiations(Duration::from_millis(300)) > 0 {}

        // What `udp::Watched` does on a receive error.
        let shared = lonely.shared();
        shared.health.transport_failed(shared.health.generation());
        assert!(!shared.health.transport_up());

        // No call from outside: the supervisor rebinds and handshakes again.
        lonely.wait_for_initiation("after the socket failed");
        assert_eq!(lonely.stats()["transport_up"], true);
        assert_eq!(lonely.stats()["listen_port"], port);
    }

    #[test]
    fn a_bind_that_keeps_failing_is_retried_with_backoff() {
        let lonely = Lonely::start();
        let shared = lonely.shared();
        let mut nowhere = lonely.config(&[]);
        nowhere["bind_interface_index"] = json!(0x7fff_fff0);
        let incomplete = lonely.engine.reconfigure(&nowhere.to_string()).unwrap();
        assert!(incomplete.is_some_and(|why| why.starts_with("configuration applied")));
        assert!(!shared.health.transport_up());

        // Retries after 0.25, 0.5 and 1 s, a couple of binds each; a
        // supervisor that wakes itself retries without pause.
        let before = shared.health.generation();
        std::thread::sleep(Duration::from_millis(1500));
        let binds = shared.health.generation() - before;
        assert!(binds < 20, "{binds} socket generations in 1.5 s");
    }

    #[test]
    fn a_panic_on_an_engine_thread_rebuilds_the_connection() {
        // The panic hook counts engine panics; `oxtun_start` installs it.
        logger::install();
        let lonely = Lonely::start();
        lonely.wait_for_initiation("on start");
        let shared = lonely.shared();
        let generation = shared.health.generation();

        let panicked = {
            let guard = lonely.engine.lock();
            let runtime = &guard.as_ref().unwrap().runtime;
            runtime.block_on(runtime.spawn(async { panic!("task lost (test)") }))
        };
        assert!(panicked.is_err());

        // A new socket generation means GotaTun's tasks were all restarted.
        let end = Instant::now() + Duration::from_secs(10);
        while shared.health.generation() == generation {
            assert!(Instant::now() < end, "the connection was not rebuilt");
            std::thread::sleep(Duration::from_millis(20));
        }
        lonely.wait_for_initiation("after the rebuild");
    }

    #[test]
    fn an_operation_that_outlives_its_caller_is_still_applied() {
        let lonely = Lonely::start();
        let (_, third) = key();
        let set_timeout = |timeout| {
            lonely.engine.lock().as_mut().unwrap().op_timeout = timeout;
        };

        // Something holds the device for longer than the caller will wait.
        let shared = lonely.shared();
        let held = shared.control.blocking_lock();
        set_timeout(Duration::from_millis(50));
        // Taken, not refused: the caller must not undo its side of it.
        let pending = lonely
            .engine
            .reconfigure(&lonely.config(&[&third]).to_string())
            .unwrap()
            .unwrap();
        assert!(pending.starts_with("timed out"), "{pending}");
        set_timeout(OP_TIMEOUT);
        // The operation was not abandoned: it runs once it can.
        drop(held);
        assert_eq!(lonely.stats()["peers"].as_array().unwrap().len(), 2);

        // The next diff starts from what the device really has: with a stale
        // record the added peer would not be known, and so not be removed.
        lonely
            .engine
            .reconfigure(&lonely.config(&[]).to_string())
            .unwrap();
        assert_eq!(lonely.stats()["peers"].as_array().unwrap().len(), 1);
    }

    #[test]
    fn handshake_times_outlive_the_session() {
        let start = Instant::now();
        let secs = Duration::from_secs;
        let mut track = PeerTrack::default();

        // Never connected, nothing sent.
        assert_eq!(track.handshake_age(start), None);
        assert!(!track.handshake_pending(start, false));

        // Initiations go out: trying, still never connected.
        track.observe(start + secs(1), None, 148);
        assert!(track.handshake_pending(start + secs(2), false));
        assert_eq!(track.handshake_age(start + secs(2)), None);

        // A session whose handshake was 3 s before the look at it.
        track.observe(start + secs(10), Some(secs(3)), 180);
        assert_eq!(track.handshake_age(start + secs(10)), Some(secs(3)));
        assert!(!track.handshake_pending(start + secs(10), true));

        // GotaTun dropped the idle session: the age keeps counting and
        // nothing is being attempted.
        track.observe(start + secs(200), None, 180);
        assert_eq!(track.handshake_age(start + secs(200)), Some(secs(193)));
        assert!(!track.handshake_pending(start + secs(200), false));

        // Traffic resumes against a dead peer: trying and failing, until
        // the attempts stop.
        track.observe(start + secs(210), None, 328);
        assert!(track.handshake_pending(start + secs(212), false));
        assert_eq!(track.handshake_age(start + secs(212)), Some(secs(205)));
        assert!(!track.handshake_pending(start + secs(210) + PENDING_WINDOW, false));
    }
}
