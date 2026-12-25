// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

// What Swift needs from the portals core: a core created here, with its function table. The limits
// are set where the C files are compiled, and Swift sees the header with different ones, so Swift only
// holds the pointer and passes it to the functions of portals.h and of this file.
#pragma once
#include "portals.h"

// Sends a frame: called with the application's context, the link the frame is for, and the frame. The frame
// is the core's own buffer: copy it before returning.
typedef void (*portals_send)(void *context, uint32_t link, const uint8_t *frame, size_t length);
// Decides whether this caller may make this call into what the core exposes: called with the application's
// context and the call, for every such call, `@enter` first. The call points into the frame being read.
typedef bool (*portals_allow)(void *context, const portal_event *call);
portals_core *portals_new(void *context, portals_send send, portals_allow allow); // NULL if out of memory
void portals_free(portals_core *core);
// Marks the unacknowledged entries on `link` to be resent at the next portal_flush, as portal_tick does for every link.
// It is no tick: no visitor becomes quiet by it.
void portals_resend(portals_core *core, uint32_t link);
// Ends a connection from this side as portal_close does, with `message` in the ended frame.
void portals_close(portals_core *core, uint32_t connection, const char *message);
// Returns whether the core uses `link`: for a connection it entered over it, a visitor whose connection opened
// over it, or a peer that was accepted over it, has not opened its connection yet, and is not quiet.
bool portals_stands(portals_core *core, uint32_t link);
// Returns whether the core holds a connection that accepts frames only from this `who`: the number that portal_arrive
// got with the frame that began the connection, or with the one that accepted a visit of this side. It holds the
// connection of a quiet peer too, which portals_stands does not count.
bool portals_holds(portals_core *core, uint32_t who);
// The limits the C files are built with, which Swift does not see in their headers: how many names one core can expose
// at the same time, how many connections it can hold at the same time, entered and hosted together, and how many levels
// deep the JSON packager converts a value.
typedef struct {
  size_t exposed, connections, depth;
} portals_limits;
extern const portals_limits portals_built;
