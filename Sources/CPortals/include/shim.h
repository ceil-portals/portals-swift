// Copyright (c) 2026 ceil.dev
// SPDX-License-Identifier: MIT

// What Swift needs of the portals core: one made here, with its table. The limits are set where
// the C files are compiled, and Swift sees the header with other ones, so Swift only holds the
// pointer and hands it to the functions of portals.h and of this file.
#pragma once
#include "portals.h"

// How a frame leaves: the app's context, the link it is for, and the frame. The frame is the core's
// own buffer: copy it before returning.
typedef void (*portals_send)(void *context, uint32_t link, const uint8_t *frame, size_t length);
// May this caller make this call into what the core exposes: the app's context, and the call. Asked for every
// such call, `@enter` first. The call points into the frame being read.
typedef bool (*portals_allow)(void *context, const portal_event *call);
portals_core *portals_new(void *context, portals_send send, portals_allow allow); // NULL: no memory
void portals_free(portals_core *core);
// Every connection on `link` says where it stands at the next portal_flush, also one with nothing
// to be confirmed, which portal_tick passes over.
void portals_say(portals_core *core, uint32_t link);
// Whether something of the core's stands on `link`: a connection it entered over it, a visitor that has come
// in over it, or a far side that was let in over it, has not come in yet, and is not quiet.
bool portals_stands(portals_core *core, uint32_t link);
// The limits the core is built with, which Swift does not see in portals.h: how many names one core exposes at
// once, and how many connections it holds at once, entered and hosted together.
typedef struct {
  size_t exposed, connections;
} portals_limits;
extern const portals_limits portals_built;
