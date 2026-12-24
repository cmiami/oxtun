// A scriptable stand-in for the engine. It includes the real header, so a
// change to the C ABI breaks this file's build.
#include "FakeEngine.h"
#include "oxtun_engine.h"
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t released = PTHREAD_COND_INITIALIZER;

static long live, next_handle = 0x1000;
static char private_key[128], public_key[128], endpoint[128], calls[512];
static int has_session, handshake_pending, transport_up = 1, tun_closed, drop_on_rebind;
static long age = -1;
static int null_stats, rebind_failures, reconfigure_mode, blocked;
static int rebinds, stats_calls, starts, stops, logger_installs, misuse;
static int bind_index = -1;

// Everything below runs with the lock held.

static void record(const char *letter) { strlcat(calls, letter, sizeof calls); }

static int stale(oxtun_engine_t *engine) {
    if ((long)engine == live) return 0;
    misuse++;
    return 1;
}

// Copies the JSON string value that follows `key` into `out`; empty if absent.
static void copy_value(const char *json, const char *key, char *out, size_t size) {
    out[0] = 0;
    const char *start = strstr(json, key);
    if (!start) return;
    start += strlen(key);
    size_t length = strcspn(start, "\"");
    if (length >= size) length = size - 1;
    memcpy(out, start, length);
    out[length] = 0;
}

static void read_document(const char *json) {
    const char *index = strstr(json, "\"bind_interface_index\":");
    bind_index = index ? atoi(index + strlen("\"bind_interface_index\":")) : 0;
    copy_value(json, "\"private_key\":\"", private_key, sizeof private_key);
    copy_value(json, "\"public_key\":\"", public_key, sizeof public_key);
    copy_value(json, "\"endpoint\":\"", endpoint, sizeof endpoint);
}

static void drop_session(void) {
    if (!drop_on_rebind) return;
    has_session = 0;
    handshake_pending = 1;
}

#define LOCKED(body) do { pthread_mutex_lock(&lock); body; pthread_mutex_unlock(&lock); } while (0)

// Controls.

void fake_reset(void) {
    LOCKED({
        has_session = 0; handshake_pending = 0; age = -1; transport_up = 1; tun_closed = 0;
        drop_on_rebind = 0; null_stats = 0; rebind_failures = 0; reconfigure_mode = 0;
        blocked = 0; rebinds = 0; stats_calls = 0; starts = 0; stops = 0; misuse = 0;
        bind_index = -1; calls[0] = 0; endpoint[0] = 0; private_key[0] = 0;
        pthread_cond_broadcast(&released);
    });
}

void fake_set_peer(int session, int pending, long age_secs) {
    LOCKED({ has_session = session; handshake_pending = pending; age = age_secs; });
}
void fake_set_transport_up(int up) { LOCKED(transport_up = up); }
void fake_set_tun_closed(int closed) { LOCKED(tun_closed = closed); }
void fake_set_drop_session_on_rebind(int drop) { LOCKED(drop_on_rebind = drop); }
void fake_set_null_stats(int count) { LOCKED(null_stats = count); }
void fake_set_rebind_failures(int count) { LOCKED(rebind_failures = count); }
void fake_set_reconfigure_mode(int mode) { LOCKED(reconfigure_mode = mode); }
void fake_block_stats(void) { LOCKED(blocked = 1); }
void fake_release_stats(void) { LOCKED({ blocked = 0; pthread_cond_broadcast(&released); }); }

char *fake_copy_calls(void) { char *copy; LOCKED(copy = strdup(calls)); return copy; }
void fake_clear_calls(void) { LOCKED(calls[0] = 0); }
char *fake_copy_endpoint(void) { char *copy; LOCKED(copy = strdup(endpoint)); return copy; }
char *fake_copy_private_key(void) { char *copy; LOCKED(copy = strdup(private_key)); return copy; }

static int read_counter(const int *counter) { int value; LOCKED(value = *counter); return value; }
int fake_rebinds(void) { return read_counter(&rebinds); }
int fake_stats_calls(void) { return read_counter(&stats_calls); }
int fake_starts(void) { return read_counter(&starts); }
int fake_stops(void) { return read_counter(&stops); }
int fake_logger_installs(void) { return read_counter(&logger_installs); }
int fake_bind_index(void) { return read_counter(&bind_index); }
int fake_misuse(void) { return read_counter(&misuse); }

// The engine ABI.

void oxtun_set_logger(oxtun_log_fn callback, void *context, int32_t max_level) {
    (void)callback; (void)context; (void)max_level;
    LOCKED(logger_installs++);
}

const char *oxtun_version(void) { return "fake-engine 0"; }

oxtun_engine_t *oxtun_start(const char *config_json, int32_t tun_fd, char **error_out) {
    (void)tun_fd; (void)error_out;
    long handle;
    LOCKED({ read_document(config_json); starts++; handle = live = (next_handle += 0x10); });
    return (oxtun_engine_t *)handle;
}

int32_t oxtun_reconfigure(oxtun_engine_t *engine, const char *config_json, char **error_out) {
    int32_t result = 0;
    LOCKED({
        if (stale(engine)) {
            result = -1;
            *error_out = strdup("engine stopped");
        } else {
            record("C");
            if (reconfigure_mode == 2) {
                result = -1;
                *error_out = strdup("refused");
            } else {
                read_document(config_json);
                if (reconfigure_mode == 1) {
                    result = 1;
                    *error_out = strdup("configuration applied; the socket could not be opened");
                }
            }
        }
    });
    return result;
}

char *oxtun_stats_json(oxtun_engine_t *engine) {
    char *document = NULL;
    LOCKED({
        if (!stale(engine)) {
            stats_calls++;
            while (blocked) pthread_cond_wait(&released, &lock);
            if (null_stats > 0) {
                null_stats--;
            } else {
                char age_text[24];
                if (age < 0) strcpy(age_text, "null"); else snprintf(age_text, sizeof age_text, "%ld", age);
                asprintf(&document,
                    "{\"listen_port\":5,\"transport_up\":%s,\"tun_closed\":%s,\"peers\":[{\"public_key\":\"%s\","
                    "\"endpoint\":%s%s%s,\"last_handshake_age_secs\":%s,\"has_session\":%s,\"handshake_pending\":%s,"
                    "\"rx_bytes\":1,\"tx_bytes\":1}]}",
                    transport_up ? "true" : "false", tun_closed ? "true" : "false", public_key,
                    endpoint[0] ? "\"" : "", endpoint[0] ? endpoint : "null", endpoint[0] ? "\"" : "",
                    age_text, has_session ? "true" : "false", handshake_pending ? "true" : "false");
            }
        }
    });
    return document;
}

int32_t oxtun_rebind(oxtun_engine_t *engine) {
    int32_t result = 0;
    LOCKED({
        if (stale(engine)) {
            result = -1;
        } else {
            rebinds++;
            record("B");
            drop_session();
            if (rebind_failures > 0) { rebind_failures--; result = -1; }
        }
    });
    return result;
}

int32_t oxtun_suspend(oxtun_engine_t *engine) {
    int32_t result = 0;
    LOCKED({ if (stale(engine)) result = -1; else record("S"); });
    return result;
}

int32_t oxtun_resume(oxtun_engine_t *engine) {
    int32_t result = 0;
    LOCKED({ if (stale(engine)) result = -1; else { record("R"); drop_session(); } });
    return result;
}

void oxtun_stop(oxtun_engine_t *engine) {
    LOCKED({ if (!stale(engine)) { live = 0; stops++; } });
}

void oxtun_string_free(char *string) { free(string); }
