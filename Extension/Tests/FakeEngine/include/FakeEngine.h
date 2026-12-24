// Controls for the scriptable engine the tunnel tests link instead of the real one.
// Calls are recorded as letters: B rebind, C reconfigure, S suspend, R resume.
#ifndef FAKE_ENGINE_H
#define FAKE_ENGINE_H

/// Back to a healthy idle engine: transport up, no session, no handshake yet.
void fake_reset(void);

/// age < 0 reports no handshake so far.
void fake_set_peer(int has_session, int handshake_pending, long age_secs);
void fake_set_transport_up(int up);
void fake_set_tun_closed(int closed);
/// Rebind and resume drop the session and leave a handshake pending, as the engine does.
void fake_set_drop_session_on_rebind(int drop);
/// The next `count` statistics calls return NULL.
void fake_set_null_stats(int count);
/// The next `count` rebinds report that no socket could be bound.
void fake_set_rebind_failures(int count);
/// 0 accept; 1 answer -1 "configuration applied..."; 2 refuse.
void fake_set_reconfigure_mode(int mode);
/// Statistics calls block until released.
void fake_block_stats(void);
void fake_release_stats(void);

/// The recorded call letters; the caller frees the string.
char *fake_copy_calls(void);
void fake_clear_calls(void);
int fake_rebinds(void);
int fake_stats_calls(void);
int fake_starts(void);
int fake_stops(void);
int fake_logger_installs(void);
/// bind_interface_index of the last document received; 0 if it had none, -1 before any.
int fake_bind_index(void);
/// The first peer endpoint of the last document received; empty if none. The caller frees it.
char *fake_copy_endpoint(void);
/// The first private key of the last document received, as written there. The caller frees it.
char *fake_copy_private_key(void);
/// Calls made on a handle that was not the live one.
int fake_misuse(void);

#endif
