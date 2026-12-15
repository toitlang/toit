# TCP conformance scenarios

The JSON files in this directory are independently authored from RFC text.
They are shared by two runners:

- `tcpip-conformance-test.toit` executes against the synchronous `Stack` with
  logical microsecond time;
- `tcpip-conformance-peer.cc` is a separate standalone Ethernet/IPv4/TCP
  implementation that drives the Toit stack through Linux TAP and AF_PACKET.

The second runner deliberately does not reuse the Toit wire codecs. It checks
the SUT's IPv4 and TCP checksums, parses its options, and matches semantic
fields independently. The peer IP in the fixture is not assigned to Linux, so
the host kernel does not generate TCP resets for the scripted conversations.
Every receive has a bounded timeout, and the containing shell test runs in an
isolated user/network namespace.

The TAP harness builds the peer with `${CXX:-c++}` (C++11) and the repository's
bundled nlohmann JSON header in its temporary directory. It uses `unshare`,
`setsid`, `ip`, `sysctl`, and `timeout` on Linux. Build the host Toit SDK and
install the normal Toit dependencies for `tests` before running it.

## Version 1 model

A document contains one `fixture` and a list of isolated-connection
`scenarios`. The deterministic runner creates a fresh stack for each; the TAP
runner uses a distinct tuple and requires terminal cleanup before the next.
Each scenario is an ordered list of closed, enumerated operations:

- `inject`: build and inject one peer TCP segment; `destination_port` defaults
  to the fixture listener and can name a closed port;
- `expect_tx`: consume and validate one SUT transmission and record its
  header for a later ICMP quote when its admission is `accept`;
- `inject_icmp_error`: independently wrap the exact IPv4 header and first eight
  TCP bytes from the immediately preceding `expect_tx` whose admission is
  exactly `accept` in an ICMPv4 error and inject it back toward the SUT;
- `advance`: move deterministic time and process every due Stack deadline;
- `expect_quiet`: require no deterministic output/event, and optionally wait a
  bounded wall-clock interval in TAP mode;
- `expect_event`: validate a typed Stack event in the deterministic runner;
  network-error expectations are also checked field-for-field by the TAP server;
- `accept`: dequeue a passive connection into a named handle, optionally
  binding its peer `source_port` (required before an application command);
- `write`: submit a nonempty application chunk of up to 4,096 bytes to
  the accepted connection. The `source_port` must match the bound handle;
- `read`: receive and verify one nonempty application chunk against a hex
  `payload` of at most 4,096 bytes, then update the receive window;
- `close_write`: close the accepted connection's sending direction without
  closing its receiving direction; like `read`, requires matching `source_port`;
- `abort`: terminate the accepted connection immediately, with matching
  `source_port`; verifies discarded queues, flights and deadline before replying;
- `assert`: check an enumerated piece of Stack/TCB state.

The deterministic runner consumes transmissions and typed events from one
ordered observation queue matching the original `Effects` order. A scenario
cannot satisfy an `expect_tx` from a later transmission while an earlier event
is pending, or vice versa.

The `source_port`, `destination_port`, `sequence`, and `acknowledgment` fields
of `expect_tx` can capture a value with `{"capture": "name"}`. Those fields,
plus `sequence` and `acknowledgment` on `inject`, can refer to it with
`{"ref": "name", "add": 1}`; the result wraps modulo 2^32. This is
intentionally not an expression language. Both runners reject unknown
operations, flags, and keys so misspellings cannot silently weaken a scenario.
They also preflight required fields, exact types and ranges, unique flags,
capture/reference ordering, canonical addresses, and command-handle lifetime.
Fixture acceptance totals must balance peer resets, graceful closes and local
aborts; actual full-TCB and compact
passive-open cleanup is checked at runtime, not inferred by preflight.
Both execute the 58 mutations in `tcp-invalid-v1.json` to guard against schema
divergence, including injected ports (which must be literal integers).
Network-error sequence references are restricted to `server_isn`, the only
per-connection sequence capture the TAP server can resolve independently.
An omitted segment `payload` means empty payload, and an omitted `mss` means no
TCP options; both conditions are checked exactly. The fixture's
`challenge_ack_burst` and `challenge_ack_refill_us` configure the per-connection
challenge limiter so a scenario can distinguish a challenge from an otherwise
identical ordinary ACK.

`accept_drop` models a frame the link accepted and the scripted peer leaves
unacknowledged. The stack starts the relevant timer when it submits the frame.

Exact logical deadlines are normative only in the deterministic runner. TAP
uses causal ordering and bounded windows because host scheduling is not a
virtual clock. Internal events and state assertions are checked only by the
deterministic runner; the TAP server independently checks exact per-source-port
accept, readability, writability, EOF, reset-closure, graceful-closure and abort counts
before printing its pass marker. The optional `expected_server.writable`,
`eof`, `graceful_closed` and `aborted` counters default to zero. The abort command
uses the test-only close reason `aborted`, distinct from a received peer reset
or graceful completion. Preflight invalidates its handle immediately, before
the expected close event; no further application command may reuse it.
The corpus ends with an ordered closed-port request/response barrier, so the
last terminal closure is known to have been processed while the peer is still
checking wire output.

## Current corpus

`tcp-rfc9293-v1.json` contains sixteen scenarios for both runners:

- passive handshake and MSS negotiation;
- an admitted-but-lost SYN-ACK and its first RTO;
- exact versus non-exact reset precedence at a zero receive window;
- CLOSED and LISTEN reset generation, including sequence wrap and RST silence;
- RFC 5961 old-ACK data-injection rejection and valid retransmission;
- the nonzero-window RST right edge, in-window RST/SYN challenges, exhausted-
  bucket outside-window SYN silence, and a data liveness probe;
- passive `SYN-RECEIVED` unexpected-SYN fallback, stale-RTO cancellation, and
  listener reuse under verified Erratum 8710;
- [RFC 3042](https://www.rfc-editor.org/rfc/rfc3042.html) small-window loss:
  grow to two SMSS, lose the first segment, queue
  more data, observe one new segment on each of the first two duplicate ACKs,
  and repair the missing segment on the third ACK before an RTO;
- application-write RTO creation, first/second repair with exponential backoff,
  and cumulative-ACK cancellation, with silence past the canceled timer;
- peer FIN with buffered data, verified application read, a CLOSE-WAIT reply,
  and graceful LAST-ACK completion;
- local half-close followed by incoming data and a verified FIN-WAIT-2 read,
  ending with a reset for cleanup (not a TIME-WAIT expiry test);
- ESTABLISHED application abort with unread receive data and unacknowledged
  send data: RST at SND.NXT, queue cleanup and silence past the canceled data RTO;
- LAST-ACK application abort: no new RST and silence past the canceled FIN RTO;
- a validated ICMPv4 Destination Unreachable quote for admitted application
  data, followed by successful ACK, write-space recovery, receive, read, and
  reset cleanup to prove the advisory is nonterminal;
- independently validated DF output and defended type-3/code-4 PMTU reduction:
  an admitted 340-byte packet records a 300-byte candidate without changing
  MSS, then its ordinary RTO retransmits only 260 payload bytes and commits the
  lower MSS. The C++ TAP peer constructs the quote without Toit codecs;
- zero send window from the handshake, queued application data, one-byte
  probes at logical seconds 1/3/7 with zero-window replies, then successful
  reopening and delivery of the remaining bytes. The deterministic runner
  checks exact deadlines; the TAP peer checks bounded silence before each
  probe and waits past the canceled eight-second successor after delivery.
  This covers the observed sequence, not indefinite endurance or device timing.
  The scenario follows [RFC 9293 section 3.8.6.1](https://www.rfc-editor.org/rfc/rfc9293.html#section-3.8.6.1).

The deterministic runner also runs `tcp-reset-limit-v1.json` to check the
stateless reset rate limit while established connections exchange data.

## Test-only application control

The TAP server remains a single-owner reactor. It demultiplexes test commands
before handing Ethernet data frames to the production `Stack`, recomputes the
next deadline after every command, and checks that every frame is transmitted
successfully. The peer sends an initial ARP announcement for its fixture
address. The control protocol belongs to the test server.

An application command is a 60-byte Ethernet frame using local experimental EtherType
[`0x88b5`](https://www.iana.org/assignments/ieee-802-numbers), fixture MAC
addresses, ASCII `TOITTEST`, two big-endian uint32 corpus
indices (zero-based scenario and step), byte `1` for request or `2` for reply,
and 29 zero padding bytes. After the final ordered wire barrier and all server
event/state/cleanup checks, the server sends a third form with both indices
`0xffffffff` and byte `3`. The peer accepts success only after this completion
marker; any surplus SUT frame necessarily arrives first and fails the run. The
server accepts only the next application command listed in its
own validated corpus; wrong indices, MACs, magic, padding, length, replay, and
extra commands fail. The payload comes from the server's corpus, never from
the command. This is isolated test coordination, not an authenticated API.

The server replies after the application command succeeds but before dispatching
its TCP effects. Reads verify the actual length and bytes before the server
dispatches any resulting window update or acknowledgment. Absent data fails the
command.
The peer waits at most one second for that exact reply and fails on
any intervening SUT frame. It neither buffers nor discards premature TCP output.
An unsolicited control reply during TCP observation also fails. Golden bytes,
malformed/replayed commands, unexpected output, and bounded waits under
unrelated traffic have focused tests. AF_PACKET direction metadata is
authoritative: only frames marked `PACKET_OUTGOING` are ignored as the peer's
own sends. Every TAP-originated frame is validated regardless of its claimed
Ethernet source/destination or EtherType, so malformed output cannot be
mistaken for quiet. All control traffic appears in the PCAP.

## Adding a scenario

Prefer a fresh source port per scenario. End established scenarios with a
valid reset or completed graceful close so the TAP server can prove cleanup and the next case starts from
a known listener-only state. Add fields to the closed v1 schema only when both
runners can validate their semantics; otherwise introduce a new version.

Run the deterministic suite with:

```sh
build/host/sdk/bin/toit analyze -Werror tests/tcpip-conformance-test.toit
build/host/sdk/bin/toit run -O1 tests/tcpip-conformance-test.toit
build/host/sdk/bin/toit run -O2 tests/tcpip-conformance-test.toit
```

Run the external peer and TAP server at either optimization level.

```sh
tests/tcpip-tap-integration.sh build/host/sdk/bin/toit
tests/tcpip-tap-integration.sh build/host/sdk/bin/toit 2
```

Each invocation creates a private Linux user and network namespace. The
namespace must support TAP, AF_PACKET and IPv6. The optional second argument
chooses the Toit optimization level and defaults to 1.

After the IPv4 corpus, a second TAP link runs the IPv6 socket server at
MTU 1280. Linux checks ICMPv6 echo, fragmentation and reassembly counters,
UDP echo, TCP transfer and orderly shutdown. This step uses Python 3 and
`ping` with IPv6 support. Its output is in `ipv6-server.log` when artifacts
are retained.

## Failure artifacts

The TAP harness preserves its temporary log directory on failure and prints
its path. If the external peer ran, that directory also contains
`conformance.pcap`. A successful run removes the directory unless
`TCPIP_KEEP_ARTIFACTS=1` is set. When running the peer directly in an isolated
namespace, pass `--pcap NEW_PATH` to retain a capture regardless of the test
result. The peer refuses to overwrite an existing capture.

Captures contain a bounded suffix of at most 1,024 frame records and 2 MiB of
captured frame bytes. Each frame is capped at 65,535 bytes, and the diagnostic
prints the number of earlier records evicted. The peer records successful
sends and received frames before decoding, including malformed and non-TCP
input. Timestamps come from userspace observation, not a kernel or hardware
timestamp; use the deterministic runner for exact timer assertions.

Failures report the scenario, one-based step number, and operation. A capture
write error during an existing test failure is secondary and does not replace
the original exception. Capture format, bounds, malformed-input retention,
socket cleanup, exclusive creation, and failure reporting are checked by
the twelve checks in `tcpip-conformance-peer-checks.h`, also run by the TAP
harness. The fixed ICMP golden additionally checks independent quote ownership,
both checksums, and one-shot consumption.
To run the schema mutations and capture/control tests without a live TAP peer:

```sh
c++ -std=c++11 -O2 -Wall -Wextra -Werror tests/tcpip-conformance-peer.cc \
  -o /tmp/toit-conformance-peer
/tmp/toit-conformance-peer --self-test \
  tests/conformance/tcp-rfc9293-v1.json tests/conformance/tcp-invalid-v1.json
```

The descriptor-cleanup check also exercises interface lookup failure when
raw sockets are permitted; without that permission it exercises socket-open
failure. The TAP harness runs it with raw-socket access in its isolated namespace.

Google packetdrill remains useful as an optional externally installed oracle,
but it and its bundled scripts are GPLv2. Do not copy, translate, or adapt
those scripts into this corpus without an explicit licensing decision. Create
new scenarios directly from the controlling RFC and record the requirement in
the conformance ledger.
