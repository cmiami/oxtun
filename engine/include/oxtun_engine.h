// Oxtun engine C ABI. FROZEN CONTRACT between the Swift Network Extension and
// the Rust engine (engine/). Change only by agreement of both sides.
//
// Threading: every function is safe to call from any thread. Calls on one
// handle are serialized internally. No function may be called on a handle
// after oxtun_stop() returns.
//
// Strings: all `const char *` in are NUL-terminated UTF-8, borrowed for the
// call. All `char *` out are owned by the caller and must be released with
// oxtun_string_free(). Private keys never appear in any out string or log.
#ifndef OXTUN_ENGINE_H
#define OXTUN_ENGINE_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

typedef struct oxtun_engine oxtun_engine_t;

// Log levels: 0 error, 1 warn, 2 info, 3 debug, 4 trace.
typedef void (*oxtun_log_fn)(void *context, int32_t level, const char *message);

// Install a process-wide log sink. Call once, before oxtun_start().
// `context` is passed back verbatim and must outlive the process.
void oxtun_set_logger(oxtun_log_fn callback, void *context, int32_t max_level);

// Static string, e.g. "oxtun-engine 0.1.0 (gotatun 0.11.0)". Do not free.
const char *oxtun_version(void);

// Start a WireGuard device.
//
// config_json: an EngineConfig document:
//   {
//     "private_key": "<base64, 32 bytes>",
//     "listen_port": 51820,            // optional, 0/absent = ephemeral
//     "mtu": 1420,                     // 68..4064; tunnel MTU already applied to the interface
//     "bind_interface_index": 14,      // optional, 0/absent = not bound. if_nametoindex() of the
//                                      // physical interface the UDP socket must use. Changing it
//                                      // via oxtun_reconfigure() opens a new socket and handshakes
//                                      // again. oxtun_rebind() re-applies the stored index.
//     "peers": [{
//       "public_key": "<base64>",
//       "preshared_key": "<base64>",   // optional
//       "endpoint": "203.0.113.7:51820", // optional; literal IP only ("[2001:db8::1]:51820"
//                                        // for IPv6). Swift resolves hostnames.
//       "allowed_ips": ["10.0.0.0/24", "fd00::/64"],
//       "persistent_keepalive": 25     // optional, seconds
//     }]
//   }
//
// tun_fd: an open utun file descriptor (packets carry the 4-byte AF header).
//   The engine dup()s it; the caller keeps ownership of the original.
//
// Returns a handle, or NULL on failure with *error_out set to a message
// (caller frees). error_out may be NULL.
oxtun_engine_t *oxtun_start(const char *config_json, int32_t tun_fd, char **error_out);

// Replace peers / endpoints / keepalives from a full EngineConfig document.
// Peers whose public key is unchanged keep their session. The private key,
// listen port, mtu and bind_interface_index are also applied if changed.
// Returns
//    0  applied;
//    1  taken, but not in full effect yet, with *error_out saying why: the UDP
//       socket could not be opened (the engine keeps retrying, see
//       transport_up), or the device did not answer within 15 s (the operation
//       goes on, and a listen-port change in it can still fail unreported);
//   -1  refused, or the engine has stopped, with *error_out set.
int32_t oxtun_reconfigure(oxtun_engine_t *engine, const char *config_json, char **error_out);

// Runtime statistics as an EngineStats document:
//   {
//     "listen_port": 51820,
//     "transport_up": true,   // a UDP socket is bound and receiving. Also false while suspended
//                             // and while there are no peers. When a bind fails the engine
//                             // retries by itself (0.25 s doubling to 5 s).
//     "tun_closed": false,    // true once the utun reported end of file: the interface is gone;
//                             // cancel the tunnel and call oxtun_stop().
//     "peers": [{
//       "public_key": "<base64>",
//       "endpoint": "203.0.113.7:51820",   // or null
//       "last_handshake_age_secs": 8,      // since the last completed handshake; keeps counting
//                                          // after the session is dropped; null only if there
//                                          // has been none since oxtun_start()
//       "has_session": true,               // a session exists now (dropped by rebind, resume,
//                                          // and 180 s after the last handshake)
//       "handshake_pending": false,        // no session, and handshake messages were sent
//                                          // within the last 15 s
//       "rx_bytes": 44879052,
//       "tx_bytes": 1258291
//     }]
//   }
// Returns NULL if the engine has stopped, or if the device did not answer within 15 s.
char *oxtun_stats_json(oxtun_engine_t *engine);

// The physical network changed (Wi-Fi <-> Ethernet, wake from sleep).
// Rebind UDP sockets and trigger a fresh handshake with every peer.
// Returns 0 on success, -1 if the socket could not be bound; the engine then
// keeps retrying in the background (watch transport_up).
int32_t oxtun_rebind(oxtun_engine_t *engine);

// Stop all tunnel activity but keep configuration (system sleep).
int32_t oxtun_suspend(oxtun_engine_t *engine);
// Undo oxtun_suspend(); performs a fresh handshake. Returns as oxtun_rebind().
int32_t oxtun_resume(oxtun_engine_t *engine);

// Stop the device and free the handle. Blocks until I/O tasks have exited.
void oxtun_stop(oxtun_engine_t *engine);

void oxtun_string_free(char *string);

#ifdef __cplusplus
}
#endif

#endif // OXTUN_ENGINE_H
