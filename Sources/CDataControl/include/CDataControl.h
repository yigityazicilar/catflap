#pragma once
#include <stddef.h>
#include <stdint.h>

typedef struct cf_dc cf_dc;
enum cf_dc_transport { CF_DC_NONE = 0, CF_DC_EXT = 1, CF_DC_WLR = 2 };
/* Pure choice after discovery; arguments mean advertised availability, not arrival order. */
enum cf_dc_transport cf_dc_choose_transport(int ext_available, int wlr_available);
/* A connection has one serial owner. Only cancel may run concurrently. */
cf_dc *cf_dc_create(void);
/* 1: ready, 0: unsupported, -1: connection failed. */
int cf_dc_open(cf_dc *connection);
/* 1: selection (possibly empty), 0: cancelled, -1: disconnected. */
int cf_dc_next(cf_dc *connection);
size_t cf_dc_type_count(cf_dc *connection);
const char *cf_dc_type(cf_dc *connection, size_t index);
/* Reads at most capacity bytes, including one overflow sentinel byte. */
int cf_dc_receive(cf_dc *connection, const char *mime, uint8_t *bytes, size_t capacity, size_t *length);
uint64_t cf_dc_selection_serial(cf_dc *connection);
int cf_dc_receive_for_serial(cf_dc *connection, uint64_t serial, const char *mime, uint8_t *bytes, size_t capacity, size_t *length);
void cf_dc_cancel(cf_dc *connection);
void cf_dc_destroy(cf_dc *connection);

/* Independent publication connection; every call belongs to its creating thread.
 * backend: 1 explicit named Wayland display, 2 explicit named X11 display.
 * open status: 1 ready, 0 unsupported, -1 failed. No implicit display fallback. */
typedef struct cf_pub cf_pub;
typedef struct cf_pub_offer cf_pub_offer;
struct cf_pub_stats {
    uint64_t submitted, started, completed, early_closed, timed_out, cancelled;
    uint64_t refused, disconnected, protocol_errors, incr_started;
    uint64_t offers, transfers, fds;
    int failed;
};
cf_pub *cf_pub_open(int backend, const char *display_name, int *status);
cf_pub_offer *cf_pub_offer_create(cf_pub *publisher, const char *lifetime);
int cf_pub_offer_add(cf_pub_offer *offer, const char *target, const uint8_t *bytes, size_t length);
int cf_pub_offer_prepare(cf_pub_offer *offer);
/* Synchronous terminal submission: 1 submitted, 0 refused, -1 possibly submitted. */
int cf_pub_offer_commit(cf_pub_offer *offer);
/* Releases the caller's prepare handle after either commit or rejection. */
void cf_pub_offer_discard(cf_pub_offer *offer);
void cf_pub_poll(cf_pub *publisher);
/* After a poll: -1 when only the descriptor need be watched, 0 to poll again at once,
 * otherwise the milliseconds until a poll is due (pipe writes, transfer deadlines). */
int cf_pub_next_wakeup(cf_pub *publisher);
void cf_pub_retire(cf_pub *publisher, const char *lifetime);
struct cf_pub_stats cf_pub_snapshot(cf_pub *publisher);
int cf_pub_descriptor(cf_pub *publisher);
/* Safe with offer handles still held: they are detached, refused by every later call,
 * and freed by cf_pub_offer_discard. */
void cf_pub_close(cf_pub *publisher);

/* Pure per-window edge accumulation between foreign-toplevel done events. */
typedef struct cf_wf_activation { int active, changed; } cf_wf_activation;
void cf_wf_activation_state(cf_wf_activation *window, int active);
int cf_wf_activation_done(cf_wf_activation *window);

/* Independent, serial-owner registry/foreign-toplevel monitor. */
typedef struct cf_wf cf_wf;
cf_wf *cf_wf_open(void);
int cf_wf_is_kde(cf_wf *connection);
int cf_wf_available(cf_wf *connection);
/* Nonblocking: 1 new activation, 0 none, -1 connection lost. */
int cf_wf_poll(cf_wf *connection);
void cf_wf_destroy(cf_wf *connection);
