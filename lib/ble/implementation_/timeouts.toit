// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
The host's time bounds, in one place.

Every bounded wait in the host names one of these instead of a literal, so
  the policy is reviewable and adjustable. Values are conservative defaults
  for a controller that answers promptly; a caller's own deadline (through
  `with-timeout`) can always be shorter.
*/

/** A controller's answer to one HCI command (Command Status or Complete). */
COMMAND ::= Duration --s=3

/** Releasing protocol state after failure: disconnects, joins, credit returns. */
CLEANUP ::= Duration --s=3

/**
The slack on top of a link's supervision timeout when waiting for its end.

A controller reports the end of a link when the peer acknowledges it, or when
  the supervision timeout passed because the peer is gone.
*/
DISCONNECT-SLACK ::= Duration --s=1

/** The end of any link: the longest supervision timeout (32 s) with slack. */
DISCONNECT ::= Duration --s=35

/** Waiting for the receive task of a closed owner to end. */
JOIN ::= Duration --s=3

/**
One ATT request's response.

A peer may ask its user, write flash, or skip connection events before it
  answers. Giving up earlier costs the link, as no other request may follow.
*/
ATT-REQUEST ::= Duration --s=30  // Core Vol 3 Part F 3.3.3 transaction timeout.

/** Draining accounted controller buffers before ending a link. */
DRAIN ::= Duration --s=3

/** Submitting one PDU: link serialization, controller credits and the transport. */
SEND ::= Duration --s=3

/** The whole SMP exchange and the encryption that follows. */
SECURITY ::= Duration --s=30  // Core Vol 3 Part H 3.4: 30 s between pairing PDUs.

/** A connection parameter update after the controller accepted the command. */
PARAMETER-UPDATE ::= Duration --s=30
/**
How long a new peripheral parameter request waits for the central to apply
  an earlier accepted one; the central refuses requests while it applies one.
*/
PARAMETER-SETTLE ::= Duration --s=2

/** An indication's confirmation (the ATT transaction timeout). */
INDICATION ::= Duration --s=30  // Core Vol 3 Part F 3.3.3.

/** A pending durable store operation (CCCD or bond record). */
STORE ::= Duration --s=3

/** Serving one ATT PDU including its application handlers. */
SERVE-PDU ::= Duration --s=10

/** Establishing an outgoing connection. */
CONNECT ::= Duration --s=10

/** Accepting one incoming connection while advertising. */
ACCEPT ::= Duration --s=30

/** The termination event of one bounded advertising window (one second of advertising plus slack). */
WINDOW ::= Duration --s=3

/** One reply on the Linux Bluetooth management socket. */
MANAGEMENT ::= Duration --s=5

/** A cancelled session worker's cleanup, as awaited by its RPC caller. */
WORKER ::= Duration --s=5
