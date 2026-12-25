// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

#include "shim.h"
#include <stdlib.h>

// The core, its function table and the application's two functions, in one block. The core comes first, so a pointer
// to it is a pointer to the block.
typedef struct {
  portals_core core;
  portal_api api;
  portals_send send;
  portals_allow allow;
} block;

static void ether_send(uint32_t link, const uint8_t *frame, size_t length, portals_core *core) {
  ((block *)core)->send(getFromState(core, context), link, frame, length);
}

static bool allow_call(const portal_event *call, portals_core *core) {
  return ((block *)core)->allow(getFromState(core, context), call);
}

// A link carries only this side's frames, so there is nothing to listen for.
static const portal_api defaults = { .etherSend = ether_send, .etherListen = portal_unshared,
                                     .etherUnlisten = portal_unshared, .allow = allow_call, .random = arc4random,
                                     PORTAL_CBOR, PORTAL_OPERATIONS };

// Ends a connection. If it has something to send, that frame is sent before the ended frame. A visitor that is still
// entering has only `@enter` to send, and does not send it again.
static void end_after_sending(portal_connection *c, portal_event *event, portal_code code, portal_bytes message,
                              bool answer, portals_core *core) {
  if (answer && getFromState(c, dirty) && (getFromState(c, hosted) || getFromState(c, opened))) core->api->say(c, core);
  defaults.end(c, event, code, message, answer, core);
}

const portals_limits portals_built = { PORTAL_MAX_EXPOSED, PORTAL_MAX_CONNECTIONS, PORTAL_JSON_DEPTH };

portals_core *portals_new(void *context, portals_send send, portals_allow allow) {
  block *b = calloc(1, sizeof *b);
  if (!b) return NULL;
  b->api = defaults;
  b->api.end = end_after_sending;
  b->core.api = &b->api;
  b->core.context = context;
  b->send = send;
  b->allow = allow;
  return &b->core;
}

void portals_free(portals_core *core) {
  free(core);
}

void portals_resend(portals_core *core, uint32_t link) {
  for (size_t at = 0; at < PORTAL_MAX_CONNECTIONS; at++) {
    portal_connection *c = &getFromState(core, connections)[at];
    if (getFromState(c, handle) && getFromState(c, link) == link && getFromState(c, count)) setInState(c, dirty, true);
  }
}

void portals_close(portals_core *core, uint32_t connection, const char *message) {
  for (size_t at = 0; at < PORTAL_MAX_CONNECTIONS; at++) {
    portal_connection *c = &getFromState(core, connections)[at];
    if (getFromState(c, handle) && getFromState(c, handle) == connection)
      core->api->end(c, NULL, PORTAL_GONE, portal_bytes_of(message), true, core);
  }
}

bool portals_stands(portals_core *core, uint32_t link) {
  for (size_t at = 0; at < PORTAL_MAX_CONNECTIONS; at++) {
    portal_connection *c = &getFromState(core, connections)[at];
    if (!getFromState(c, handle) || getFromState(c, link) != link) continue;
    if (!getFromState(c, hosted) || getFromState(c, opened) || getFromState(c, quiet) < PORTAL_QUIET_TICKS) return true;
  }
  return false;
}

bool portals_holds(portals_core *core, uint32_t who) {
  for (size_t at = 0; at < PORTAL_MAX_CONNECTIONS; at++) {
    portal_connection *c = &getFromState(core, connections)[at];
    if (getFromState(c, handle) && getFromState(c, who) == who) return true;
  }
  return false;
}
