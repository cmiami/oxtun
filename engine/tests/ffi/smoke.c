// SPDX-License-Identifier: MIT
//
// Proves that engine/include/oxtun_engine.h and the static library agree:
// compiled as C against the real header and linked against the real archive.
#include "oxtun_engine.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <unistd.h>

static int failures = 0;
static int log_lines = 0;

#define CHECK(condition)                                                  \
    do {                                                                  \
        if (!(condition)) {                                               \
            fprintf(stderr, "FAIL %s:%d: %s\n", __FILE__, __LINE__, #condition); \
            failures++;                                                   \
        }                                                                 \
    } while (0)

static void on_log(void *context, int32_t level, const char *message) {
    CHECK(context == &log_lines);
    CHECK(level >= 0 && level <= 4);
    CHECK(message != NULL);
    log_lines++;
}

int main(void) {
    // Null-tolerant before anything is set up, and without a logger.
    oxtun_string_free(NULL);
    oxtun_stop(NULL);
    CHECK(oxtun_stats_json(NULL) == NULL);
    CHECK(oxtun_rebind(NULL) == -1);
    CHECK(oxtun_suspend(NULL) == -1);
    CHECK(oxtun_resume(NULL) == -1);
    CHECK(oxtun_reconfigure(NULL, NULL, NULL) == -1);
    CHECK(oxtun_start(NULL, -1, NULL) == NULL);

    oxtun_set_logger(on_log, &log_lines, 4);

    const char *version = oxtun_version();
    CHECK(version != NULL);
    CHECK(strncmp(version, "oxtun-engine ", 13) == 0);
    CHECK(strstr(version, "(gotatun 0.11.0)") != NULL);
    printf("version: %s\n", version);

    // Invalid JSON: NULL handle and an owned error string.
    char *error = NULL;
    oxtun_engine_t *engine = oxtun_start("{ not json", 0, &error);
    CHECK(engine == NULL);
    CHECK(error != NULL && strstr(error, "not valid JSON") != NULL);
    printf("invalid JSON: %s\n", error ? error : "(null)");
    oxtun_string_free(error);

    error = NULL;
    CHECK(oxtun_start("{}", 0, &error) == NULL);
    CHECK(error != NULL && strcmp(error, "private_key: missing") == 0);
    oxtun_string_free(error);

    // error_out may be NULL.
    CHECK(oxtun_start("{}", 0, NULL) == NULL);

    error = NULL;
    CHECK(oxtun_reconfigure(NULL, "{}", &error) == -1);
    CHECK(error != NULL);
    oxtun_string_free(error);

    // A full life cycle on a socketpair standing in for the utun.
    int fds[2];
    CHECK(socketpair(AF_UNIX, SOCK_DGRAM, 0, fds) == 0);
    const char *config =
        "{\"private_key\":\"AAECAwQFBgcICQoLDA0ODxAREhMUFRYXGBkaGxwdHh8=\","
        "\"mtu\":1420,\"peers\":[{"
        "\"public_key\":\"ICEiIyQlJicoKSorLC0uLzAxMjM0NTY3ODk6Ozw9Pj8=\","
        "\"endpoint\":\"127.0.0.1:9\",\"allowed_ips\":[\"10.0.0.0/24\"]}]}";
    error = NULL;
    engine = oxtun_start(config, fds[0], &error);
    CHECK(engine != NULL);
    CHECK(error == NULL);
    if (engine != NULL) {
        char *stats = oxtun_stats_json(engine);
        CHECK(stats != NULL);
        CHECK(stats != NULL && strstr(stats, "\"listen_port\":") != NULL);
        CHECK(stats != NULL && strstr(stats, "\"last_handshake_age_secs\":null") != NULL);
        printf("stats: %s\n", stats ? stats : "(null)");
        oxtun_string_free(stats);

        CHECK(oxtun_reconfigure(engine, config, &error) == 0);
        CHECK(error == NULL);
        CHECK(oxtun_suspend(engine) == 0);
        CHECK(oxtun_resume(engine) == 0);
        CHECK(oxtun_rebind(engine) == 0);
        oxtun_stop(engine);
        // The handle is gone; a late call fails instead of crashing.
        CHECK(oxtun_stats_json(engine) == NULL);
    }
    close(fds[0]);
    close(fds[1]);

    CHECK(log_lines > 0);
    printf("log lines forwarded: %d\n", log_lines);

    if (failures != 0) {
        fprintf(stderr, "%d check(s) failed\n", failures);
        return 1;
    }
    printf("ffi smoke: ok\n");
    return 0;
}
