# oxtun-engine

The WireGuard engine of Oxtun: a Rust static library that the Swift packet
tunnel extension links. It wraps Mullvad's
[GotaTun](https://github.com/mullvad/gotatun) and exposes the C ABI in
[`include/oxtun_engine.h`](include/oxtun_engine.h).

The extension hands over a utun file descriptor and a JSON configuration.
From there the whole packet path is Rust: utun frames in and out (with their
4-byte address family header), WireGuard over UDP, timers, statistics.

## Layout

| Path | Contents |
| --- | --- |
| `include/oxtun_engine.h` | The C ABI. Frozen; shared with the Swift side. |
| `src/ffi.rs` | The exported functions: null checks, panic containment, handle registry. |
| `src/engine.rs` | One device and its tokio runtime; reconfiguration diff, suspend, rebind, stats, and the supervisor that reopens a lost UDP socket. |
| `src/health.rs` | What the I/O paths report about themselves: socket up, tun closed. |
| `src/config.rs` | `EngineConfig` JSON parsing and validation. |
| `src/utun.rs` | utun I/O for GotaTun (`IpSend` / `IpRecv`). |
| `src/udp.rs` | UDP socket binding: safe against port collisions on macOS, optionally bound to an interface, watched for receive errors. |
| `src/logger.rs` | `tracing` events forwarded to the C log callback, with repeats merged; the panic hook. |
| `.cargo/` | Keeps the builder's home directory out of the archive (see Build). |
| `staticlib/` | Packages the crate as `liboxtun_engine.a` (see below). |
| `tests/` | Integration, interoperability, C smoke test and a benchmark. |

## Build

Requires rustup and the Xcode command line tools. `rust-toolchain.toml` pins
the exact Rust version, 1.101.0, for every build here; `rust-version` in
`Cargo.toml` (1.95) is only the minimum the code and GotaTun need.

```sh
cd engine
cargo build --release
# target/release/liboxtun_engine.a

cargo build --release --target x86_64-apple-darwin
# target/x86_64-apple-darwin/release/liboxtun_engine.a
```

Link the archive with `-liconv` (in Xcode: `libiconv.tbd`). No frameworks are
needed. The full list rustc reports is `-liconv -lSystem -lc -lm`:

```sh
cargo rustc -p oxtun-engine-staticlib --release -- --print native-static-libs
```

Run cargo from inside `engine/` (or a directory below it) when the archive is
meant to ship. `.cargo/config.toml` there wraps rustc and the C compiler so
that the paths compiled into panic messages start with `/cargo`, `/rustup` or
`/engine` instead of the builder's home directory; cargo only reads that file
when it is started below `engine/`. To check an archive:

```sh
strings -a target/aarch64-apple-darwin/release/liboxtun_engine.a | grep -c "$HOME"   # 0
```

A target directory built before the wrappers existed has to be removed once;
cargo does not rebuild dependencies for them. `RUSTC_WRAPPER` or a
target-specific `CC_<triple>` in the environment would replace the wrappers,
so `tests/ffi_smoke.sh` fails if the archive contains a home directory or
volume path.

The archive comes from the `staticlib` workspace member rather than from this
crate directly. Cargo cannot apply link-time optimization to a crate built as
both `staticlib` and `rlib`, and the tests need the `rlib`.

## Test

```sh
cd engine
cargo test                    # unit, integration and interoperability tests
sh tests/ffi_smoke.sh         # C program against the header and the archive
cargo test --release --test throughput -- --ignored --nocapture   # loopback micro-benchmark
```

Nothing needs root. The tests give each engine one end of a datagram
socketpair in place of a utun and connect engines over UDP on 127.0.0.1,
using keys generated on the spot.

- `tests/tunnel.rs` runs two or three engines in one process through the C
  ABI: handshake, traffic in both directions, reconfiguration, suspend and
  resume, rebind, stop under load.
- `tests/interop.rs` checks the engine against a second WireGuard endpoint
  written for the test on the `snow` Noise library, in both handshake roles.
- `tests/ffi_smoke.sh` also verifies that the archive exports exactly the
  functions the header declares and contains no path of the build machine.

### Live test against a real server

`tests/live.rs` runs the engine against a real WireGuard server, using a
wg-quick client config that you supply. No config ships with this repository
and none must ever be added to it; the test reads the file at run time and
prints no keys, endpoints or addresses.

```sh
OXTUN_LIVE_CONF=/path/to/your-client.conf \
    cargo test --release --test live -- --ignored --nocapture
```

| Variable | Meaning |
| --- | --- |
| `OXTUN_LIVE_CONF` | Path to a wg-quick file. Without it the test does nothing. |
| `OXTUN_LIVE_PING` | IPv4 host to ping through the tunnel. Default: the first host of the first IPv4 `AllowedIPs` network. |
| `OXTUN_LIVE_IDLE_SECS` | Length of the idle check. Default 150; 0 skips it. |
| `OXTUN_LIVE_LOG` | If set, also prints the engine's log of the idle period, with addresses and keys blanked. |
| `OXTUN_LIVE_QUICK` | If set, runs only the handshake, the pings and the idle check. |
| `OXTUN_LIVE_KEEPALIVE` | Overrides the config's `PersistentKeepalive`, in seconds; 0 turns it off. |
| `OXTUN_LIVE_ACTIVE` | If set, pings every 2 s during the idle check instead of staying silent. |
| `OXTUN_LIVE_ECHO` | If set, the fake utun answers ICMP echo requests sent to the tunnel address, as a real interface would. |
| `OXTUN_LIVE_WIRETAP` | If set, sends through a local UDP relay that lists the type, size and time of every WireGuard message in both directions during the idle check (received keepalives do not show in the engine's counters). |
| `OXTUN_LIVE_BIND_IF` | Interface name (for example `en0`) whose index is passed as `bind_interface_index`. |
| `OXTUN_LIVE_REFERENCE` | If set, skips the engine and runs `live_idle_with_independent_client` instead: the independent endpoint from `tests/reference` dials the server and then only listens. Use it to tell a server's idle behaviour from the engine's. |

It still uses a socketpair in place of a utun, so it needs no root and changes
no interface, route or DNS setting. It checks, in order: time to the first
handshake; 20 ICMP echo round trips; that an identical `oxtun_reconfigure`
keeps the session; `oxtun_rebind`; `oxtun_suspend` and `oxtun_resume`; that
keepalives hold the session through an idle period; a short paced burst of
full-size packets; a clean stop. The whole run takes about four minutes and
sends a few hundred kilobytes.

While it runs, the server sees this identity at the test's address, so any
other device using the same config loses its tunnel until it speaks again. A
local firewall has to allow the test binary's outbound UDP.

With `OXTUN_LIVE_LOG`, every packet the server sends into the tunnel unasked
during the idle check is listed by protocol and size. Some servers start a new
handshake whenever a peer has been quiet for some fixed time; that shows as a
"new handshake" count far above one per two minutes, with both the engine and
the independent client, and stops when `PersistentKeepalive` is shorter than
the server's limit.

## Behaviour worth knowing

- The engine duplicates the utun descriptor and sets `O_NONBLOCK`. File status
  flags are shared between duplicates, so the caller's descriptor becomes
  non-blocking as well.
- Handshakes are started proactively on start, resume, rebind, and for peers
  that a reconfiguration adds or re-points, without waiting for traffic.
- `oxtun_rebind` closes the UDP socket, binds a new one on the same port and
  drops every session.
- The engine heals its own UDP transport. If a bind fails (rebind, resume,
  a new private key or interface), or the socket later stops receiving, or a
  task on the engine's threads panics, a supervisor rebinds with a delay that
  doubles from 0.25 s to 5 s until it works, then handshakes with every peer.
  `oxtun_rebind` and `oxtun_resume` return -1, and `oxtun_reconfigure` 1,
  whenever they leave a device that should have a socket without one, however
  often they are repeated; `transport_up` in the statistics tells when it is back.
  While suspended no socket is expected and they return 0. A fixed `listen_port` that stays taken is logged
  once and retried for as long as it takes.
- `transport_up` is the plain state of the socket, so it is also false while
  suspended and while the device has no peers.
- `tun_closed` becomes true when reading the utun descriptor reaches end of
  file or fails with `ENXIO`: the interface is gone, the engine stops reading
  it, and only `oxtun_stop` is useful from then on. Other read errors are
  retried ten times a second. Neither case has been produced on a real utun;
  the tests use socketpairs.
- `last_handshake_age_secs` counts from the last completed handshake and
  keeps counting when the session is dropped (resume, rebind, or 180 s
  without a new handshake). It is null only until the first handshake since
  `oxtun_start`. `has_session` says whether a session exists now.
  `handshake_pending` is true while there is no session and the engine sent
  something to the peer within the last 15 s, which without a session can
  only be handshake messages. Byte counters are cumulative.
- A control call waits at most 15 s. The operation behind it is never cut
  short: after a timeout it still runs to completion, and later calls queue
  behind it. A timed-out `oxtun_reconfigure` returns 1: taken, not refused.
- `bind_interface_index` in the configuration binds the UDP socket to that
  interface (`IPV6_BOUND_IF`, which on the dual-stack socket also governs
  IPv4). Changing it through `oxtun_reconfigure` opens a new socket and
  handshakes again, so a `oxtun_rebind` after such a call would only do the
  same a second time; call it for a path change that leaves the index as it
  was. An index that does not exist leaves the engine without a
  socket (`transport_up` false) and retrying.
- `mtu` must be between 68 and 4064, at start and on reconfiguration.
  GotaTun's packet buffers are a fixed 4096 bytes and a data message adds 32.
- Handles are registry keys, not pointers. A call on a stopped handle fails
  cleanly instead of touching freed memory.
- Log lines at info level and above are merged: the first of a run of
  identical lines is forwarded, repeats within 30 s are counted, and the
  count follows as "(repeated N more times in 30 s)". Debug and trace lines
  are never merged. Panics are logged at error level with their message and
  source location before the call that hit them returns its error.
- UDP is one dual-stack socket on `[::]`. On macOS such a socket can be bound
  next to another process's IPv4 socket on the same port and then receives no
  IPv4 traffic, so `src/udp.rs` claims the port on IPv4 first. An explicit
  `listen_port` that is in use on either family is an error at start.

## Dependencies and licences

This crate is MIT licensed, like the rest of Oxtun.

It depends on GotaTun 0.11.0 (tag `v0.11.0`), which is licensed under the
Mozilla Public License 2.0. GotaTun is used unmodified as a Cargo dependency;
none of its source is copied into this repository. Its `ring` crypto backend
is selected so that the build needs no CMake. Distributing a binary that
contains GotaTun requires telling recipients where to get its source.

The other direct dependencies are `tokio`, `tracing`, `serde_json`, `base64`,
`ipnetwork`, `zeroize` and `libc`. `Cargo.lock` is committed and pins
everything.
