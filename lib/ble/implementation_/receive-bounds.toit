// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Native ingress limits that constrain controller-to-host HCI flow control.

Transports backed by a fixed-slot native queue implement $ReceiveBounds so
  `hci.initialize` can cap `HOST_BUFFER_SIZE` to the slot payload limit and
  reject credit counts that could overflow the native ingress ring.
*/
interface ReceiveBounds:
  /** Maximum complete HCI packet size (including packet-type byte) accepted on ingress. */
  max-packet-size -> int

  /** Native packet-slot capacity, or null when the OS kernel owns queuing. */
  receive-queue-capacity -> int?

  /**
  Whether the controller keeps the receive credits of a link that has ended.

  According to the specification, a controller takes back the credits of packets
    that the host hasn't acknowledged when a link ends. If it doesn't,
    the host has to return them.
  */
  keeps-credits-of-ended-links -> bool
