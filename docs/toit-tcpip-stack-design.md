# A TCP/IP stack integrated with Toit

Current state and remaining work are tracked in
[`toit-tcpip-status.md`](toit-tcpip-status.md).

## Executive summary

Replacing lwIP with a TCP/IP stack written in Toit is plausible, and it could
remove important structural problems rather than merely exchange one protocol
implementation for another. In particular, it can put connection state,
queues, timers, and most packet ownership under the same allocator and garbage
collector as the rest of the system. It can also make buffer limits runtime
policies instead of firmware-wide compile-time constants.

The recommended architecture is:

- one privileged Toit stack instance per network interface, living in the
  process that provides that interface;
- the existing `NetworkService` as the compatibility boundary, with TCP and
  UDP proxied to the provider on embedded targets;
- a pure, synchronous protocol core driven by events and injected interfaces
  for the link, clock, randomness, memory policy, and tracing;
- a single-owner reactor for all mutable protocol state;
- external, ownership-tracked frame buffers at the native driver boundary and
  ordinary movable Toit objects everywhere else;
- an indexed binary min-heap for deadlines, normally with only one heap entry
  per connection or protocol object;
- a TLS-aware stream-buffer interface that keeps TLS logically above TCP but
  allows an audited TLS engine to consume and produce ownership-tracked chunks;
- a deterministic virtual-link test rig as a first-class part of the design,
  not a later testing convenience.

The first release target is replacement of lwIP across the ESP32 family,
including the applicable transports on variants without integrated Wi-Fi.
The `esp32-tcpip` Makefile target builds firmware without lwIP that installs
the Toit-stack Wi-Fi provider; the default firmware still uses lwIP. Current
state is tracked in [`toit-tcpip-status.md`](toit-tcpip-status.md).

The first hard problem is the ESP-IDF link boundary. TCP itself is well
specified, but the stack is useless unless Wi-Fi and Ethernet frames can enter
and leave Toit with correct lifetime, backpressure, and thread behavior.
Espressif documents support for a custom TCP/IP stack, and its Wi-Fi glue
already retains RX buffers through a custom reference object. We should prove
that this can be expressed with a small, supportable Toit VM bridge before
committing to the full stack.

The second hard problem is memory ownership across Toit processes. Toit can
move external byte arrays between processes without copying, but doing so
neuters the sender. That is excellent for received packets and an explicit
owned-write API, but it does not preserve the existing `write` contract, under
which the caller may reuse its buffer. The compatibility path therefore still
needs one copy on send. That is acceptable: it removes lwIP's additional pools
and copies, while an opt-in ownership-transfer API can provide a genuinely
zero-copy path.

This document describes the intended system rather than a chronological
roadmap. The acceptance gates near the end say what must be true before the
new stack can replace lwIP.

## Implementation status

The implementation lives in `lib/net/tcpip`. The raw ESP32 Wi-Fi binding
queues driver buffer handles and exposes each received frame as a scoped
byte-array view during synchronous handling. It invalidates the view
before returning the buffer. TCP, UDP and IPv4 reassembly copy any bytes
they keep after handling a frame.

## Why the current boundary is expensive

The existing lwIP-backed ESP32 TCP path crosses three ownership domains:

1. the application Toit heap;
2. C++ resource objects and the lwIP thread;
3. lwIP PCBs, pbufs, pools, and compile-time buffer limits.

On receive, [`tcp_esp32.cc`](../src/resources/tcp_esp32.cc) copies pbuf data
into 496-byte on-heap Toit byte arrays. On transmit it calls `tcp_write` with
`TCP_WRITE_FLAG_COPY`, so lwIP copies application bytes into its own storage.
UDP receive similarly copies pbuf payloads into a new Toit byte array in
[`udp_esp32.cc`](../src/resources/udp_esp32.cc). TCP and UDP also share a
global native `needs_gc` flag and turn it into a `CROSS_PROCESS_GC` request.

This arrangement has several consequences:

- buffer capacity is split between lwIP pools and Toit heaps, so free memory in
  one domain cannot naturally relieve pressure in the other;
- queue sizing is largely a build-time choice (for example TCP send and receive
  windows, PCB counts, mailbox sizes, and pbuf counts);
- the VM cannot see the graph that makes native memory live and therefore
  cannot make good collection or compaction decisions from it;
- packet data is copied at boundaries even where ownership could have moved;
- a single lwIP thread serializes native work but is reached through blocking
  cross-thread calls;
- allocation failures discovered in callbacks are too late to retry safely in
  several paths.

The replacement should be judged on whether it removes these properties. A
Toit wrapper around another opaque native stack would not meet the goal.

## Scope and compatibility envelope

The architectural seams should support dual-stack networking, even if the
first replacement configuration has the narrower feature set that the ESP32
path actually exposes today.

Required compatibility surface:

- Ethernet II and loopback links;
- IPv4 routing for a host, ARP, ICMPv4, UDP, and TCP;
- DHCPv4 client for station mode and DHCPv4 server for access-point mode;
- UDP broadcast, multicast, IGMP membership, connected UDP, and reuse options;
- TCP client, listener, accept, half-close, immediate close, keepalive,
  `TCP_NODELAY`, and backpressure;
- existing `net`, `net.tcp`, `net.udp`, DNS, CoAP, and TLS consumers;
- Wi-Fi station, Wi-Fi access point, and Ethernet providers;
- host loopback and a TAP-backed host interface for testing.

The design must not bake in IPv4 assumptions. Addresses, endpoint keys,
checksums, pseudo-headers, route lookup, and extension-header parsing need
family-aware interfaces. The IPv6 capability seam includes ICMPv6, Neighbor
Discovery, SLAAC, multicast listener behavior, and Path MTU discovery. These
are a coherent unit; “parse 16-byte addresses” alone is not IPv6 support.

Out of scope for the replacement criterion unless a product requires them are
forwarding/router mode, NAT, raw sockets exposed to applications, IPsec, PPP,
6LoWPAN, and advanced TCP extensions such as MPTCP. Hooks should exist where
they are structurally cheap, but speculative features must not complicate the
core state machines.

DNS is implemented in Toit above UDP/TCP and should remain above the socket
boundary. TLS is
also logically above the socket boundary, but its record buffers and TCP's
stream buffers must be co-designed. TCP must not know TLS record formats or
keys. It should expose ownership and backpressure primitives that prevent TLS
from adding another pair of long-lived byte queues. TLS is therefore an
important adjacent design concern and an acceptance workload, not part of the
TCP state machine.

## Architectural overview

```text
 application processes
   net / net.tcp / net.udp / TLS / DNS
                    |
          NetworkService client
                    | RPC + resource notifications
                    v
 interface provider process (high priority)
   NetworkService provider and socket resources
                    |
             socket command API
                    v
   +---------------------------------------------+
   | single-owner stack reactor                  |
   |                                             |
   | socket registry and readiness               |
   | TCP | UDP | ICMP                            |
   | IPv4 | IPv6                                 |
   | ARP | NDP | multicast | DHCP                |
   | routes | reassembly | memory governor       |
   | deadline queue | metrics | trace            |
   +---------------------------------------------+
                    |
             RawLink interface
                    v
   native buffer/event shim, TAP, or virtual link
                    |
          Wi-Fi / Ethernet / test peer
```

### One stack owner per interface

A physical interface has one MAC address, address configuration, neighbor
cache, route set, ephemeral-port namespace, and incoming packet stream. It
therefore needs one authoritative stack owner. Running a stack in every
application process would require a native demultiplexer that is already much
of a network stack, would duplicate caches and timers, and would make listener
and ephemeral-port behavior ambiguous.

The stack should live in the network provider process. On ESP32 this means the
Wi-Fi or Ethernet provider advertises `PROXY_TCP | PROXY_UDP` in addition to
the operations it already proxies. The existing
[`NetworkService`](../lib/system/api/network.toit), resource handles, automatic
cleanup on client death, and proxy socket classes provide a useful migration
boundary. The public `net` API does not need to change to select the new stack.

There may be one stack per provider/interface or a small system-wide routing
domain owning several interfaces. Start from an explicit `Stack` object that
can own multiple `Interface` objects; configure one interface per provider
unless real multi-homing is needed. This avoids global singletons and keeps
multi-interface routing possible.

### Pure core, impure bindings

The protocol core must not call VM primitives, sleep, read wall-clock time,
invoke application callbacks, or know about ESP-IDF. Its entry points should
look conceptually like:

```text
handle-frame(interface, frame, now)
handle-command(socket-command, now)
handle-timeout(owner, kind, generation, now)
poll-output(now)
```

Each call runs to completion without awaiting. It mutates core state and emits
typed effects: transmit this frame, make this socket readable, complete this
connect, report this error, or update the next deadline.

The bindings provide:

- `RawLink`: receive, transmit, MTU, MAC address, link state, and multicast
  filter control;
- `Clock`: monotonic microseconds and an interruptible wait until a deadline;
- `Entropy`: cryptographic bytes for initial sequence numbers and ephemeral
  ports;
- `MemoryPolicy`: admission and per-owner/global byte budgets;
- `Observer`: counters and optional structured tracing.

Production bindings use the Toit runtime and native link shim. Tests use a
manual clock, seeded entropy, and virtual links. The same core code runs in
both.

### Single-owner reactor

All mutable protocol state belongs to one reactor task. Native callbacks only
enqueue link events and wake the provider process. RPC handler tasks submit
socket commands and wait for completion/readiness; they do not mutate TCP
state themselves. Timer expiry is another event in the same queue.

This gives the stack a total event order and removes locks from TCP internals.
It also makes packet replay deterministic. The reactor processes bounded
batches and yields between them so a receive flood or timer storm cannot
starve service RPC, link-state handling, or the rest of the VM.

The reactor must never call arbitrary application code while a state
transition is in progress. Readiness becomes state on a socket resource plus a
notification, not a callback into a client.

### Layer boundaries

Packets travel upward as validated views and downward as build plans:

- link layer validates the Ethernet header and selects ARP, IPv4, or IPv6;
- IP validates lengths, version-specific headers, destination ownership, and
  fragmentation state, then produces an IP payload view and metadata;
- transport validates its header and checksum before endpoint lookup and state
  mutation;
- a socket receives byte views or datagrams and exposes readiness;
- transmit code resolves a route and neighbor, constructs headers into
  reserved headroom where possible, and hands an owned frame to `RawLink`.

Protocol layers return explicit dispositions such as `accepted`, `drop`,
`reply`, `defer-for-neighbor`, and `resource-refused`. Malformed network input
must never escape as a Toit exception that terminates the provider process.

### Suggested module decomposition

The exact directories can follow SDK conventions, but dependencies should
form this shape:

```text
stack
  buffer, cursor, checksum
  deadline-queue, clock, entropy, memory-policy, observer
  wire
    ethernet, arp, ipv4, ipv6, icmp4, icmp6, udp, tcp-options
  internet
    routes, interfaces, neighbors, fragmentation, multicast
  transport
    endpoint-registry, udp-sockets
    tcp
      serial-numbers, connection, receive, sender, rto, congestion
  configuration
    dhcp-client, dhcp-server, address-lifecycle
  bindings
    network-service, raw-link, virtual-link, tap-link
```

`wire` modules only decode and encode bytes. They do not look up sockets or
schedule timers. `internet` owns address and next-hop behavior. `transport`
owns application endpoints. `configuration` uses the public UDP/interface
core rather than reaching around it. `bindings` translate effects and
readiness but contain no protocol decisions.

Tests mirror these boundaries. The pure modules must import neither service
code nor a production link implementation. This dependency rule is more
important than the eventual filenames: it is what lets the entire protocol
core run unchanged with a manual clock and virtual link.

## Buffer and memory model

### Packet representation

Ownership and parsing are separate concerns. The eventual driver-facing unit
should be an owned byte buffer plus a range, not a new owning object for every
header:

```text
PacketBuffer
  storage: owned external ByteArray or driver lease
  start: first live byte
  end: one past last live byte
  capacity
  immutable/shared state
  optional release token

checked parser range
  ByteArray reference
  from, to
```

Receive parsing advances ranges; it does not copy or physically remove headers.
Transmit buffers reserve worst-case link/IP/transport headroom and prepend
headers by moving `start` backward. A `BufferChain` is allowed for TCP queues,
fragment reassembly, and application writes, but the driver boundary may
coalesce it if the hardware requires one contiguous frame.

Prefer standard `bytes[from..to]` slices for already validated, transient
subranges. Keep the small `PacketView` checked parser range where nullable
`byte-at`/integer/subview reads materially simplify truncation handling; it is
not a second ownership system. Do not replace packet parsing wholesale with
`io.Reader`: its buffering, exception, and dispatch behavior is useful for
streams but not automatically cheaper or safer for an in-memory datagram.
Likewise, consider a fixed-capacity `io.Buffer` only when bytecode and memory
measurements beat the existing exact-size `ByteArray` builders and endian
helpers.

Both ByteArray slices and `PacketView` are mutable aliases and keep their full
backing array alive. `PacketView.retain` is an explicit independent, mutable
snapshot for retention/ownership boundaries. Mutable input is copied into a
right-sized owned array; immutable driver leases may instead share backing
through a separately tracked range and independent copy-on-write wrapper.
Neither source nor snapshot mutation changes the other. Ordinary slices retain
their existing alias semantics, including following their parent's COW write.

One driver frame admits at most eight retained ranges, including nested ranges
and retired descriptors awaiting an owning-process drain. Each range reserves
its own right-sized spill storage before publication. GC may retire the original
full-frame descriptor and free its reservation while independent ranges keep
the single driver lease alive. Spill copies live ranges before releasing the
driver once. Unsupported storage, detached leases, exhausted range quotas or
native preparation failure use an owned copy. Empty snapshots do not lease.
This is explicit range retention, not automatic compaction of ordinary slices
or a union-of-overlapping-ranges representation. UDP receive admission uses it;
TCP's receive store still copies. Native metadata and fallback reservations
are additional to logical protocol queue charges; see `raw-wifi-ledger.md`.

A packet accepted by a protocol state machine is treated as immutable except for
uniquely owned header headroom, but the language does not enforce that promise.
Never give two authoritative owners a shared mutable packet buffer. Checksums
should iterate over chains rather than forcing coalescence; do not add a native
checksum/CRC primitive until profiling identifies it as a material bottleneck.

`PacketBuffer`, bounded collections, and the indexed deadline queue remain
implementation-local or separately packaged building blocks. Their existence
does not require inventing parallel replacements for standard byte APIs.

### Receive ownership

For ESP-IDF Wi-Fi, the RX callback supplies a frame and an opaque buffer handle
that must be returned to the driver. The default shim queues bounded pointers
and metadata, copies a successfully read frame into owned Toit storage, and
releases the driver handle before delivering the result. Fallible result/frame
allocation precedes queue consumption. A failed read leaves queued input owned
for retry or close. Caller views never retain driver credits in this mode.

The optional export policy creates a read-only external descriptor with reserved
fallback storage. Its driver handle is released after the last visible view
retires, or when explicit spill preserves the bytes in fallback storage.

No native code may retain a pointer into the moving Toit heap. A leased frame
is external/pinned storage; its small Toit wrapper is movable. Release must be
safe from the correct ESP-IDF context, possibly by enqueueing a release command
back to the native driver task. The same abstraction can wrap malloc-backed
host/TAP frames.

Keeping arbitrary Wi-Fi buffers leased for a long TCP receive window could
starve the driver. The default avoids that lifetime by copying at delivery and
bounding queued driver retention to half the finite pool, capped at eight.
The export policy instead limits retention to a quarter, capped at four, and
spills into pre-reserved storage on pressure or close. Both policies keep driver
credits charged until the corresponding release has completed, and sustained radio
progress and full-stack performance must be measured for the selected policy.

### Transmit ownership

There are two contracts:

1. Compatibility `write(data, from, to)` leaves caller data usable and
   mutable. The stack must copy accepted bytes into a network-owned buffer
   before reporting them written.
2. An optional `write-owned(buffer)`/owned-datagram contract transfers an
   external buffer to the stack. The sender is neutered, matching Toit's
   existing zero-copy inter-process message behavior. TCP retains the buffer
   for retransmission until it is acknowledged.

The ordinary path still improves over the current design: it performs one
intentional copy into final network-owned storage instead of copying into lwIP
and maintaining a second allocator and buffer pool. The owned path can be
zero-copy across the provider RPC boundary and, where ESP-IDF's by-reference
TX supports it, through the Wi-Fi driver.

Small writes should be coalesced according to TCP/Nagle and sender silly-window
avoidance rules before a frame is allocated. This avoids turning Toit's object
allocation rate into packet rate.

### Dynamic budgets and backpressure

Garbage collection is not a substitute for admission control. A
`MemoryGovernor` should account for at least:

- leased driver RX bytes;
- network-owned external buffer capacity;
- TCP send bytes, receive bytes, and out-of-order bytes per connection;
- UDP queued datagrams per socket;
- fragment reassembly bytes per source and globally;
- neighbor-resolution queues, listener backlogs, and control blocks;
- bytes owned by each service client.

Every queue has a soft target, a hard maximum, and a minimum useful reserve.
Targets may grow and shrink with observed throughput, RTT, consumer rate, and
system memory. Hard maxima and per-client quotas prevent one peer or container
from consuming the stack.

TCP advertises receive capacity derived from committed buffer space. Once
space has been advertised, the stack should not assume it can reclaim that
commitment merely because memory pressure increased. It can stop growing the
window, advertise zero after accepted data fills the commitment, and resume
when the application reads. UDP is lossy by contract: on queue exhaustion it
drops according to a documented policy and increments a counter.

GC requests happen at reactor quiescent points, never from a driver callback
or halfway through a TCP transition. Because connection graphs, timers, and
queues are Toit objects, ordinary collection can reclaim dead state and full
compaction can move it. Only external packet storage and native lease records
remain pinned, and their sizes must be registered as external memory pressure.

The design should include deliberate low-memory behavior: refuse a new
connection or drop a new packet before partially mutating an existing
connection. Operations that require several allocations reserve their total
budget first and commit state only after all indispensable objects exist.

## Deadline engine

Network protocols create many logical timers: TCP retransmission, delayed ACK,
persist/zero-window probes, keepalive, user timeout, SYN retransmission,
TIME-WAIT, neighbor reachability, ARP expiry, DHCP lease transitions,
fragment-reassembly expiry, multicast reports, and deferred driver retries.

### Data structure

Use an indexed binary min-heap. Each entry contains:

```text
deadline_us     absolute Time.monotonic-us value
tie_breaker     increasing sequence number for deterministic FIFO ties
owner           typed DeadlineOwner reference tracked by the GC
owner_id        numeric identity used only for traces and diagnostics
kind            small enum, not a closure
generation      changes whenever the logical timer is rearmed
heap_index      supports indexed removal and rescheduling
armed           explicit lifecycle state
```

The operations are `arm`, `rearm`, `cancel`, `peek`, and `pop-due`, with
`O(log n)` mutation and `O(1)` next-deadline lookup. Indexed cancellation is
preferred over lazy tombstones: network timers are canceled frequently, and
unbounded stale entries are exactly the kind of latent memory growth this
project is meant to remove.

The tie breaker makes tests and packet traces stable. Deadlines use Toit's
64-bit monotonic microsecond clock, which is unaffected by wall-clock changes
and can span deep sleep. Protocol policy decides what elapsed deep sleep means
for a lease or connection; the queue itself only orders absolute deadlines.

### One scheduled entry per owner

A TCP connection may have many logical deadlines, but it normally needs only
one global heap entry: the earliest current deadline. Its TCB stores the
individual deadline fields and a bitset of reasons. After an event, it
recomputes its earliest deadline and rearms its heap entry. The same pattern
works for a DHCP client, neighbor entry, and fragment-reassembly record.

This bounds heap size close to the number of live protocol objects, reduces
allocation churn, and lets related expirations be processed together. It also
makes cancellation on connection close unambiguous.

### Wait and dispatch semantics

The timer task sleeps until the root deadline, but insertion of an earlier
deadline must interrupt and rearm that sleep. Conceptually it waits for either
“queue epoch changed” or “deadline reached”. Only one native VM timer is needed
for the whole stack.

When awake, the reactor:

1. snapshots monotonic `now`;
2. pops a bounded number of due entries;
3. ignores an entry if its generation no longer matches its owner;
4. dispatches `owner.on-deadline(kind, generation, now)` after the queue
   mutation is complete;
5. allows the handler to rearm itself;
6. rereads the clock and yields after the batch budget.

Entries never contain closures. A narrow `DeadlineOwner` reference keeps the
owner alive while its timer is legitimately armed and moves safely during GC;
closing the owner must cancel that entry. Closures could capture unrelated
object graphs, hide ownership, and permit surprising reentrancy. Typed owners,
numeric trace IDs, and small enums are easier to inspect and serialize.

### Timer tests and metrics

The queue needs exhaustive invariant tests after every randomized operation:
heap ordering, index correctness, exactly-once firing, cancellation,
rescheduling earlier and later, equal deadlines, generation rollover policy,
clock jumps, and callback-driven rearming. Model-based tests can compare it to
a slow sorted list.

A manual clock lets a test advance directly to the next deadline without
sleeping. Protocol tests should assert both packets and the next scheduled
deadline. Production metrics include active timers by kind, firings,
cancellations, rearm count, maximum lateness, timer-storm yields, and heap high
watermark.

A hierarchical timing wheel may outperform a heap at very large timer counts,
but its granularity and cascade complexity are poor tradeoffs for the expected
embedded connection counts. The deadline API should hide the implementation so
measurements can justify a later change without touching protocols.

## TCP design

TCP is a state machine plus four difficult subsystems: serial-number
arithmetic, receive reassembly, retransmission/congestion control, and timers.
Those should be visibly separate modules rather than one large connection
class.

### Connection identity and state

Endpoint lookup uses interface/routing-domain, address family, local address,
local port, remote address, and remote port. Listener matching and connected
lookup are separate. Ephemeral port allocation and initial sequence numbers
use injected cryptographic entropy and avoid global predictable counters.

The TCB contains the RFC 9293 send and receive variables, negotiated options,
socket state, buffer accounting, and its logical deadlines. State transitions
are table-driven or grouped by state with explicit event types. Every
transition must leave invariants checkable in debug/test builds.

Use a dedicated 32-bit serial-number type with modular `<`, `<=`, range, and
distance operations. Ordinary integer comparisons are forbidden for sequence
numbers. Wraparound cases belong in every relevant unit-test table.

### Receive path

Validate checksum, header length, flags, segment acceptability, and endpoint
before allocation proportional to peer-controlled lengths. Trim data outside
the receive window. The reassembly queue is an ordered set of non-overlapping
intervals referencing immutable buffer views; insertion trims duplicates and
merges adjacency without copying payload.

Moving contiguous data to the socket receive queue advances `RCV.NXT`. The
advertised window comes from committed free capacity, not a fixed lwIP
constant. Reading can transfer whole external chunks to another process when
possible; partial reads retain a view or copy only when ownership transfer
requires a whole buffer.

RFC 5961 data-injection hardening is enabled. After the sequence and ACK-bit
checks, an acknowledgment is accepted only within the inclusive serial range
`SND.UNA - MAX.SND.WND` through `SND.NXT`; an ACK outside that range is
challenged and its text/FIN is discarded. `MAX.SND.WND` is the largest peer
window observed on the connection. The lower edge and its modulo-2^32 wrap are
tested directly, while the shared deterministic/TAP corpus proves that text on
an ACK one below the edge is not delivered and a valid retransmission is.

After RST classification, SYN has precedence over ordinary sequence
acceptability in every synchronized state. Therefore an outside-window SYN is
challenge-ACKed and consumes the same per-TCB token bucket as an in-window SYN;
its text and FIN are ignored. This ordering also applies to active-origin
`SYN-RECEIVED` and to `SYN|URG`; unsupported ordinary urgent-data delivery
remains separate. A valid simultaneous-open SYN-ACK instead completes the
handshake directly: its SYN must repeat the original peer sequence and its ACK
must exactly acknowledge our SYN, without RST/FIN/URG. This normal handshake
path does not consume challenge tokens or wait for their refill. Other SYNs
retain challenge precedence. The standalone native Linux simultaneous-open
campaign verifies first-crossed-SYN-ACK completion, sequence wrap, recovery from
lost first SYN-ACKs, 16 KiB exact data and graceful release under O1/O2. Its
scaling-enabled Linux profile exposes a 63-byte peer-window interoperability
limitation, documented in `tcp-rfc9293-ledger.md`; Toit does not apply a scale
that the handshake did not negotiate. Direct tests cover nonzero and zero
windows, serial wrap, `FIN-WAIT-1`, TIME-WAIT, RST+SYN precedence,
exhaustion/refill, and subsequent data liveness. Stack tests additionally prove
publication rollback for established and active-opening full TCBs. The external
corpus first spends the configured bucket on other challenges and then proves
an outside-window SYN is silent rather than receiving an unmetered sequence
ACK. TIME-WAIT input now has its own constant-size sender projection and reuses
the same prepared Stack publisher. Challenge tokens and duplicate-FIN 2MSL
restarts commit only after static effect publication; failures roll back the
caller effect prefix, IP identification, neighbor state, pending bytes, and
deadline ownership. Silent RST and acceptable non-FIN input use an
allocation-free lane that still advances the TCB generation, preventing a
stale ARP-held advisory ACK from escaping.

At a zero advertised window, ordinary acceptability remains deliberately
strict: only a zero-length segment at `RCV.NXT` is acceptable. Reset processing
is classified first from `SEG.SEQ`, not from the overlap of any attached
payload: an exact sequence terminates the TCB, another sequence inside a
nonzero window produces a challenge ACK, and an outside sequence is silent.
Thus an exact zero-window RST still works when payload, FIN, or the otherwise
unsupported URG flag makes its segment length nonzero, without admitting that
payload. Urgent-data delivery itself is not implemented and remains an
explicit RFC-profile deviation.

Out-of-order data has strict per-connection and global byte and fragment
budgets. Quota admission is a scalar first pass; peer-controlled novel ranges
are copied only after admission. Prepared fragments, queue capacity,
notifications, and ACK output are complete before receive state becomes
authoritative. When a budget is exhausted, discard new out-of-order data while
preserving in-order progress and ACK behavior. Overlap handling must be
deterministic and covered by adversarial tests because it is a common source of
evasion and corruption bugs.

The in-order receive queue also needs a distinct object/metadata policy. A byte
limit is not enough when a peer can deliver one-byte segments. Any chunk cap or
coalescing design must account for peak scratch memory and must not pretend that
an already-advertised TCP window vanished without exercising the corresponding
drop, window-shrink, and retransmission behavior.

### Send, loss recovery, and congestion control

The send queue records sequence ranges, immutable payload views, transmission
count, send timestamps, and acknowledgement state. ACK processing trims or
releases views rather than copying the remaining bytes. Retransmission reuses
the same data.

The baseline must implement the requirements referenced by RFC 9293, including
RFC 6298 RTO calculation with Karn's algorithm and exponential backoff, and a
conformant congestion-control algorithm: RFC 5681 slow start, congestion
avoidance, fast retransmit, and timeout response, with RFC 6582 NewReno partial
ACK recovery when SACK is unavailable. Congestion control is not a performance
extra; it is required for Internet-safe TCP.

Keep congestion control behind a small strategy interface, but implement only
one strategy until the common sender is stable. SACK, timestamps, ECN, RACK,
and PLPMTUD can fit later without changing socket or link APIs. The code and
tests should explicitly record unsupported negotiated options rather than
silently assuming they exist.

Packetization accounts for MSS, route MTU, Nagle, sender silly-window
avoidance, peer window, and congestion window. It emits a build plan that can
reference queued payload; checksum generation operates across header and
payload chains.

The current stream API has no PUSH argument, which RFC 9293 permits. In that
profile the sender must not retain data indefinitely and marks the last segment
with no queued tail as PSH. MSS-sized prefixes do not receive PSH while later
queued bytes remain. Nagle and sender silly-window avoidance may delay a short
tail, but ACK progress and the bounded SWS override release it. Receiver-side
PUSH notification remains absent unless a future public API gives it useful
semantics.

### Selective acknowledgment split

SACK is directional. The first bounded slice implements only the RFC 2018
receiver role: when the peer's SYN contains SACK-Permitted, this stack may put
SACK blocks in later ACKs for that peer's retained out-of-order data. It must
not advertise SACK-Permitted in its own SYN or SYN-ACK until sender-side SACK
processing and RFC 6675 recovery are implemented. SYN cookies explicitly omit
and do not restore SACK permission until their authenticator carries that bit.

The receiver's sorted retained interval set is authoritative. Never advertise
quota-rejected bytes, never discard an advertised interval merely to relieve
pressure, and coalesce adjacent metadata into wire-contiguous blocks. An ACK
contains at most four half-open ranges. The triggering retained block comes
first when cumulative ACK did not advance; remaining space prefers a bounded
recent-first history and then current intervals, omitting duplicate/subset
blocks. History owns sequence pairs only, no payload and no timer, and clears
when the gap set empties. DSACK is outside this profile.

SACK options increase the TCP header by up to 36 bytes. Every standalone or
piggybacked ACK builder therefore computes its actual option length before
packetizing data and caps payload by both peer MSS and
`path MTU - IPv4 header - actual TCP header`; the fixed 20-byte TCP-header
assumption is not valid on that path. Selection, option construction, effect
publication, and projected receive/history commit remain one prepared
transaction.

Sender-side SACK is a distinct later slice. Use a bounded sorted union of
admitted unacknowledged ranges and RFC 6675 `IsLost`, `SetPipe`, and `NextSeg`
semantics; repeated or semantically invalid SACK data grants no duplicate-ACK
or Limited Transmit credit. Scoreboard exhaustion falls back to RTO/NewReno and
never acknowledges or releases payload. Before that work, separate logical
`Flight_` payload ownership from individual transmission-attempt authority:
one logical range can have several arbitrary subrange repairs, but the current
single receipt/awaiting-admission slot can represent only the latest prefix
attempt. Cumulative ACK remains the only authority that releases send chunks.

### Passive open and SYN-flood resistance

An unconfirmed passive open is not a full connection. It lives in a separate
compact SYN cache with its own strict global bound, a per-listener half-open
bound, and small secret-selected buckets that bound lookup and collision
work. The bucket is derived from the keyed tuple-dependent server ISN; a remote
sender cannot select it before observing a SYN-ACK. When a listener, bucket, or
global quota is full, insertion replaces only the oldest compact entry in that
scope. Completed accepts and full TCBs are never selected as victims.

The compact record owns:

- listener identity and the IPv4 four-tuple;
- client ISN/`RCV.NXT`, server ISN/expected ACK, peer window, and peer MSS;
- route MTU and next hop plus the validated ingress Ethernet source;
- SYN-ACK retry count/current RTO and one indexed deadline entry;
- one monotonically changing link-admission receipt generation.

It deliberately owns no stream queues, reassembly fragments, Reno object,
general connection timer set, or retained input frame. Initial and timeout
SYN-ACKs go directly to the retained ingress link address. Initial SYN-ACKs are
also admitted through the listener-local response allowance described above.
This prevents an
on-link spoof flood from multiplying each cache entry into neighbor state and
ARP traffic. No retransmission deadline exists until the link accepts the
corresponding receipt. A duplicate while admission is pending is ignored; a
duplicate after admission is ignored until its 500-ms spacing boundary, then
emits the same TCP segment, invalidates the old
receipt, consumes the same finite retransmission budget as timeout retries, and
rearms only after the replacement is admitted. Link loss, retry exhaustion,
eviction, rejection, listener close, and interface teardown cancel the entry
and make late receipt callbacks harmless. Timeout backoff is recorded
separately from duplicate-driven retransmission so promotion restores the
correct RTO while still applying RFC 6298's conservative post-SYN floor.

Initial insertion is a publication transaction. A pure planner selects the
minimum oldest victims in listener, then selected-bucket, then global order and
constructs the exact replacement cache without mutating live state. All
victim receipt/deadline snapshots, one grouped half-open delta per affected
listener, the new entry, direct-L2 frame, receipt, and effect wrapper exist
before the final validation and static append. Commit replaces the cache,
applies bounded listener scalars, invalidates victim receipts/deadlines, and
advances identification/ordinal state without allocation. Accepted pending
children are never eviction victims; if they alone fill the combined backlog,
the SYN is refused without changing the cache. Application ISS-source reentry
revalidates both compact and full tuples. A monotonic link generation rejects
down/up ABA both across that callback and the final testable publication hook,
so a stale ingress MAC never regains authority merely because the link boolean
returned to `up`.

An ACK promotes only after SYN-ACK admission plus tuple, flags,
`ACK == ISS + 1`, and receive-window sequence acceptability have been checked.
Full-TCB capacity is checked at that point, so a SYN flood cannot consume slots
reserved for active or live connections. Promotion initializes one
`TcpConnection` from cached metadata, transfers the listener's half-open
accounting to its accept queue, installs a proven on-link peer address in the
bounded neighbor cache when space permits, and passes payload/FIN on the third
packet through ordinary synchronized-state processing. If full-TCB allocation
or capacity is unavailable, the ACK is dropped and the compact record remains
eligible for a later retransmission.

That transfer is a publication transaction, not merely a state transition.
The unpublished TCB processes third-ACK payload/FIN against a private
projection of the shared out-of-order budget. The exact accept-deque, full-TCB,
and compact-cache replacements; shared-budget adoption; output and notification
effects; IP identification; optional final-MAC neighbor proof or ARP-held
advisory ACK; and all first-arm deadlines are allocated before one final
validation and static append. The commit adopts quota and assigns prepared
ownership without rollback or allocation. Failure therefore leaves the
compact record, receipt/deadline, listener, shared quota, caller effects,
neighbor map, and IP identification exact. On-link promotion learns the current
final ACK's source MAC, not the older SYN source. A full neighbor table may
omit the advisory ACK but does not prevent establishment. Reentrant same-tuple
promotion wins; link down/up and neighbor-map ABA invalidate the stale outer
transaction without clobbering the inner state.

The same guarantee now applies inside the ordinary TCB handshake paths.
`TcpHandshakeCompletion` prepares validation, serial arithmetic, copied RTO/
Reno state, response segments, and result actions while the old SYN flight is
authoritative. `Stack` stages those actions in private effects, journals IPv4
identification and neighbor creation/last-use state, reserves the destination
effect batch through a statically dispatched non-reentrant append, and only
then commits the TCB by assignment. Failure restores the
old state, receipt, deadline, effects, and neighbor accounting for an exact
retry. A receipt-bearing replacement SYN/SYN-ACK must be admitted for the
transition; rejection of the receipt-zero final ACK does not undo a valid
establishment because the peer will retransmit its SYN-ACK. For those direct
full-TCB handshake transitions, third-handshake ACK payload or FIN is
deliberately not consumed immediately: the ACK covers the old `RCV.NXT`, so the
peer retransmits the text/FIN after establishment and the normal receive
transaction can own it. Compact promotion instead owns and transactionally
processes third-ACK payload/FIN as described above.

SYN cookies are an overflow fallback, not a replacement for these invariants.
When listener half-open, selected cache bucket, or global cache pressure would
otherwise evict a compact record, the stack preserves that record and may emit
a stateless direct-L2 SYN-ACK. Its 32-bit sequence XORs the peer IRS with a
three-bit conservative MSS class, an epoch-slot bit, and a 28-bit SipHash tag.
The domain-separated MAC binds a unique listener instance, link-invalidation
generation, full tuple, IRS, full 15-second epoch, and MSS class under two
independently rotating 128-bit secrets. Current and previous epochs validate;
link loss invalidates the MAC generation and zeroes both keys without allocating.
Because the wire tag is 28 bits, cryptographic invalidation retains the normal
2^-28 forgery/collision probability; the listener's separate admitted-epoch
and generation gate provides exact stateful lifecycle invalidation.

Initial cookie response generation is itself a prepared publication boundary.
The application-supplied entropy source may reenter Stack, so lazy key
installation snapshots cookie generation, epoch floor, both key identities,
and both key epochs across that callback; a mismatch wipes the private
replacement and rejects the outer generation. Stack additionally snapshots
listener identity/backlog/cookie generations, exact tuple ownership, link and
configuration authority, reassembly authority, IP identification, response
bucket state, and statistics. It builds the MAC, direct-L2 SYN-ACK, receipt, and
effect privately, validates again after the test hook, statically appends the
effect, then assigns the prepared identification, token/refill, and generated
counter. A validated entropy-source failure consumes the listener and cookie
attempt tokens because the bounded external work occurred. Reentry or lifecycle
invalidation consumes neither. Effect construction or publication failure
consumes no response token. This is intentionally different from verification
work on an incoming final ACK, which remains consumed after successful
authentication even if later transport publication fails.

Cookie validation is enabled per listener/epoch only after its SYN-ACK receipt
is admitted by the link. Full and compact tuple lookup takes precedence, and
promotion rechecks TCB/backlog capacity before allocation. Response generation
has a default burst-eight, 20/s global token bucket. Candidate MAC verification
has an independent per-listener burst-16, 50/s bucket because parsing, native
SipHash, result handling, and admission checks all have finite CPU/allocation
cost. A reviewed dedicated O2 ESP32-D0WD-V3 benchmark measured a median 2,314
valid and 2,323 invalid core checks/s, but only 434 eligible-invalid full-Stack
frames/s. The former 250/s default therefore exceeded the intended DoS-work
budget: its linear share of that isolated loop is roughly 58% per saturated
listener. The 50/s default gives an estimated 12%; four listeners give a 46%
linear estimate, not a measured multi-listener result. Driver/reactor ingress
overhead is excluded, so end-to-end CPU can be higher. This is deliberate
fail-closed load shedding: exhaustion can drop a pure final ACK, and a
server-first peer is not guaranteed to retransmit it. Per-listener partitioning
prevents one service from consuming every listener's allowance. Invalid
candidates are silent while cookie validation is active.

The same benchmark measured median core and admitted full-Stack generation at
2,530/s and 239/s; the global 20/s response limit is therefore an 8% linear
estimate in that isolated workload. Its sampled memory pass observed 218/172
bytes of allocation pressure per core generation/verification and 1,340/862
bytes per full-Stack generation/eligible-invalid verification. Pure final-ACK
and 1,200-byte data+FIN promotion allocated at most 8,836 and 11,248 bytes,
respectively, from `handle-frame` entry to the prepared-promotion precommit
hook. Those are reviewed, warmed-process operation-boundary measurements with
preallocated reused ingress frames. They are not exact transient native peaks:
the current ESP32 allocator does not expose a trustworthy minimum-free/high-
water value.

After those abuse-control checks, valid cookie promotion uses the same prepared
passive-open publisher as compact promotion. The distinction is deliberate:
the verifier token, refill state, MAC work, and validated counter are consumed
security work and remain consumed even if route selection, allocation, a test
hook, or publication later fails. Everything created from the authenticated
result is transactional. A private receive-budget projection owns the
unpublished TCB and any third-ACK payload/FIN state; the exact listener accept
deque and TCB replacement, optional on-link final-MAC neighbor or off-link
ARP-held advisory ACK, effect batch, IP identification, and first deadlines
are constructed before static effect publication and an allocation-free
commit. Cookie promotion does not decrement the listener's compact half-open
count.

The final proof covers the exact registered listener, its admitted cookie epoch
and cookie generation, the cookie-manager identity and monotonic current epoch,
link/configuration generations, exact TCB and compact-cache identities, shared
receive quota, neighbor state, and IP identification. It intentionally does
not require verifier tokens or statistics to equal their pre-validation
values. Recursive same-tuple promotion therefore leaves one inner winner;
listener replacement, link down/up ABA, future-time epoch advancement, and
neighbor-map reentry reject the stale outer transaction without undoing the
new authoritative state. Focused tests also prove exact off-link payload/FIN
retry and that hostile destination `Effects` overrides are never called.
The low-level fixed-seed corpus includes tag-preserving coupled IRS and MSS
forgeries, so it exercises their independent MAC binding rather than merely
corrupting the extracted tag. Stack boundary tests admit current-minus-one
receipts exactly, consume current-minus-two receipts without resurrection on a
clock rollback, and prove that a failed publication consumes both its verifier
token and validated-work counter. Missing ACK plus ACK-bearing SYN, RST, and
URG combinations are rejected before candidate verification and consume no
verifier token or validation counter.

The production two-stack fault harness also exercises the lifecycle as a wire
protocol rather than only through direct Stack calls. It loses an admitted
epoch-zero cookie SYN-ACK, lets the active opener's SYN RTO cross into epoch one,
loses the fresh cookie's pure final ACK, and promotes from the retransmitted
ACK-bearing data. The captured third packet then recreates the deliberately
removed server TCB while epoch one is current and again when epoch one is the
previous epoch; epoch three rejects it through admission gating. Every replay
teardown checks exact TCB, compact-cache, listener, wire-queue, receive/
reassembly, reachable/incomplete-neighbor, retained-neighbor-byte, and deadline
accounting. Independent review found no remaining high- or medium-severity
issue in this scenario or the flag/work table.

Cookies do not provide one-time semantics. If a promoted tuple is removed, a
captured final ACK—including payload or FIN—can be replayed until its cookie
expires. The compact cache therefore remains primary, the lifetime stays below
30 seconds, and applications still require their own authentication/replay
rules. Before window scaling, timestamps, SACK, or ECN are enabled, the cookie
format needs authenticated encodings for those negotiations or the cookie path
must explicitly decline them.

### TCP timers

Each connection maintains at least these logical deadlines:

- retransmission/SYN retransmission;
- delayed ACK;
- persist/zero-window probe;
- keepalive;
- user timeout;
- TIME-WAIT;
- optional coalescing/pacing deadline.

Only the earliest is placed in the global heap. Timer handlers take an explicit
`now`, can emit more than one action if several logical deadlines have passed,
and then recompute the next deadline. RTO state is updated only by the sender
logic; the generic timer queue knows nothing about backoff.

### Close and resource failure

Application half-close, peer FIN, abort/RST, timeout, client-process death, and
interface loss are distinct events. Closing a service client must close all
its socket resources without leaving TCBs reachable through timers or lookup
tables. TIME-WAIT records can be smaller than live TCBs but still consume an
explicit quota.

When memory cannot be reserved for a new SYN, prefer dropping it (letting the
peer retransmit) or a deliberate stateless defense over damaging an existing
connection. Never convert an internal allocation failure into an invalid TCP
transition.

## IP, UDP, and link-support protocols

### Parsers and builders

Packet parsing should use checked cursor operations over a byte view. A parser
returns either a typed immutable header plus payload range or a precise drop
reason. It validates minimum sizes, declared lengths, option/extension lengths,
fragment offsets, checksums, and integer arithmetic before indexing.

Builders compute their required headroom and final size before reserving a
buffer. Header representations are semantic objects, not packed native structs
or casts over packet memory. This makes byte order and bounds explicit and
keeps parsing safe when GC moves the wrapper objects.

### IPv4 and fragmentation

The host path performs route selection, local/broadcast/multicast destination
checks, TTL handling, ICMP errors, and Path MTU behavior. The current ESP32
configuration disables IPv4 and IPv6 input reassembly. That can define a narrow
product compatibility profile, but it does not close general IPv4 host
compatibility: receive reassembly remains a production roadmap requirement.

Fragment reassembly is one of the highest-risk components. It
requires per-source and global quotas, overlap policy, sparse-fragment limits,
expiry, and rejection of impossible final lengths. It must use buffer views
and release all fragments atomically on timeout or invalidation.

The bounded engine is now integrated with Stack, with copied
sparse ranges, tuple/per-source/global admission, exact-duplicate handling,
overlap quarantine, ECN checks and allocation-before-publication ordering.
Expiry transfers the original fragment-zero quote for rate-limited ICMP
reporting under the common deadline budget. The engine retains the expired
entry while Stack performs fallible reporting; an exception leaves its original
deadline/quote retryable and restores the shared ICMP limiter. Successful or
deliberately suppressed/rejected reporting then releases the entry without a
further callback. Collector-boundary real allocation failures have host retry
tests, distinct from ordinary internal frame-allocation coverage.
Local-unicast UDP/TCP/ICMP receive,
authority-loss cleanup, receive/send size separation and large Echo reply
fragmentation have O1/O2 production-path tests. Linux TAP passes bidirectional
4,000-byte fragmented Echo exchange. `VirtualNetwork` now accepts owner-selected
UDP receive and reassembly policies, including when backing a proxied service.
Direct/proxied tests cover larger receive, cancellation, expiry and close without
changing the send MTU or granting clients control over provider memory limits.
Limited and connected-subnet UDP broadcasts now share the bounded receive and
reassembly path. Broadcast send permission is reactor-owned endpoint state;
output bypasses ARP and stages wire output plus bounded local delivery before
committing either queue accounting or the IP ID. Broadcast port-unreachable
and reassembly-expiry ICMP responses are suppressed. The unicast route selector
remains unicast-only. Scope and evidence are in
[`udp-broadcast-ledger.md`](udp-broadcast-ledger.md).
Shared UDP ports now map to bounded endpoint chains, while reactor read/error
state is keyed by endpoint identity. Fan-out prepares every admitted delivery
and its queue stores before one effect publication. Closing one endpoint must
unlink only that endpoint, and teardown must walk the complete chain. This
foundation does not itself enable multicast membership or define native
reuse-port distribution semantics; see
[`udp-shared-binding-ledger.md`](udp-shared-binding-ledger.md).

The IGMPv2 host core uses bounded immutable membership records and prepared
projections. Its opt-in Stack control plane joins per-interface references,
v1 compatibility and report timers to prepared output and an indexed deadline.
Link/address recovery reports current memberships without dropping references
or prematurely expiring v1 mode. The codec supplies Router Alert reports/leaves
and Ethernet mapping; Stack validates IGMP envelopes and complete IP groups.
Configured interfaces accept group registration while disconnected, including
an AP before its first station associates. Ownership limits still apply;
offline publication emits no packets and arms no report timers. Link recovery
reports retained groups with fresh timers, while offline leave/close removes
the corresponding references. Core, direct/proxied adapters and both classic
pre-association radio assignments qualify this behavior.
Socket-owned groups now use eight records per endpoint and 64 charged records
per Stack, including pending retirement. Close/GC detaches existing records
without preparing IGMP output; a zero pending-work wakeup drives transactional
reference release later. The retired chain contains no endpoint or wrapper
references, and closed endpoints immediately stop receiving. Raw interface
leaves cannot consume socket-owned references. Multicast UDP filters both the
exact group/MAC and each endpoint membership, including reassembled input;
output bypasses ARP and joins bounded loopback delivery to wire publication.
TTL defaults to one; zero is local-only. Public multicast/reuse/interface APIs
now use reactor-owned options and the existing service indexes. Interface
selection is automatic or pinned to the current single-interface address;
disappearing explicit addresses block multicast output until reset. Failed or
canceled auto-join acquisition closes its new socket, while cancellation does
not undo a committed mutation on an existing socket. Radio filters, separate
container death and broader lifecycle/peak-memory qualification remain open.
See [`igmp-ledger.md`](igmp-ledger.md) and
[`udp-multicast-ledger.md`](udp-multicast-ledger.md) and
[`udp-multicast-api-ledger.md`](udp-multicast-api-ledger.md) for evidence and limits.
An independent C++11 UDP/AF_PACKET peer additionally checks kernel-generated
fragments, reordered/tiny fragments, 8,000-byte UDP delivery, hostile-input
accounting, timeout quotes and expired-tuple reuse against O1/O2 TAP servers.
Nine malformed header/fragment vectors additionally require a zero-retention
delivery barrier. The peer retains bounded Ethernet PCAP diagnostics on failure
(optionally on success), with exact encoding, eviction and failure-path tests.
Captures use userspace observation timestamps and do not establish wire latency.
A four-seed native extension checks 64 randomized valid fragment plans, exact
duplicates, all header lengths and sixteen bad-checksum/same-tuple retries.
Each delivery verifies payload identity and zero retained fragment state. This
adds a reproducible independent oracle, not cross-implementation differential
coverage; bounded PCAPs retain only the tail of the larger campaign.
IPv4 option input now uses bounded TLV/padding validation instead of rejecting
every extended header. Unimplemented options are ignored, source routing is
explicitly rejected, and the full original fragment-zero header is charged,
reconstructed and quoted. Late-header maximum-size checks and IHL-relative ICMP
suppression have regressions. Full-header errors fit small MTUs through direct
or ARP-resolved ICMP fragmentation; option-specific handling and application
option APIs remain open, as does general UDP output fragmentation.
ARP-request handling prepares its reply and result before learning the neighbor;
pending output and the ARP reply share one static publication batch before
pending storage is released. Neighbor learning now prepares the reachable
deadline's counters, heap path and storage before publishing that batch. For
ordinary retained packets it preflights the concrete byte setter, then fills
Ethernet headroom with direct stores in the trusted publication block; it does
not copy the packet or enter nested replace/endian helpers after publication.
After the reentrant testing hook, learning validates pending TCP receipt and
advisory-generation authority again, as well as exact neighbor/timer state.
A changed TIME-WAIT owner can invalidate a queued advisory ACK while leaving
the neighbor's frame/token references unchanged; losing learning publishes
nothing, and retry learns the MAC while discarding that stale packet.
Focused host process-heap-limit tests now exercise
actual allocator failure and successful same-owner retry in cached/ARP-resolved
ICMP output and standalone reassembly. They do not establish exhaustive
allocation-site coverage, provider survival, native/physical-memory exhaustion
or device behavior.
Separate host-envelope provider/client images now exercise forced client
termination with queued UDP, a blocked receive and incomplete fragments. O1/O2
checks per-client socket/queue/waiter release while another network client keeps
shared IP reassembly alive, survivor delivery, expiry and port reuse. Last-client
termination instead closes the backend and clears fragment state before expiry.
This is real container resource cleanup over a virtual link, not provider-crash,
physical-OOM or device evidence. UDP registration/waiter/error removal is now
allocation-free, and the wrapper retains ownership until the Stack confirms
closure, leaving failed calls retryable. This fixes the allocating-close orphan
and a reproduced heap-pressure close/retry hang. A separate abandoned-owner
heap fixture now verifies GC-driven UDP cleanup with no application retry,
including runs with missing control finalizer callbacks. UDP uses weak ownership
instead of a Toit finalizer; listener and TCP-connection weak ownership are
described above. Other allocation sites and exhaustive provider-OOM coverage
remain open.
UDP admission has a separate host heap-cap fixture: failed eighth-socket opens
preserve seven live owners and queued payloads, then permit exact port/capacity
reuse after cap restoration. This does not identify every allocation site or
prove post-bind publication OOM coverage.
`ipv4-reassembly-ledger.md` records the evidence and remaining provider-death/device,
broader-profile, peak-memory, independent-review and true-OOM gates; receive
reassembly is not general UDP-send fragmentation.

### UDP

UDP validates length and checksum, then looks up a connected or bound socket
using explicit reuse/multicast rules. A datagram remains atomic. Receiving into
a full socket drops the datagram and records why; it never partially queues
one. Sending either accepts the whole datagram or reports backpressure/error.

The current receive path prepares payload/metadata and its return result,
reserves endpoint queue capacity, then statically publishes a prepared readiness
edge before allocation-free enqueue and byte/count commit. It never calls an
overridable collector with a partially committed queue. Ordinary/fragmented
regressions cover a collector attempting reentrant receive; large-MTU host
heap-limit tests cover failure and retry with empty or already-readable queues.
Fragmented ordinary UDP is now delivered through an engine completion block
before the old fragment entry is released. Delivery exceptions preserve the
original pieces, byte charge and deadline; success or deliberate checksum/full
queue rejection releases the tuple. Real heap-limit tests require post-assembly
allocation failures and final-fragment-only retry at O1/O2. This intentionally
keeps old fragments, the assembled IPv4 packet and the UDP copy live together
until commit, so individual quotas do not establish the combined peak budget.
ICMP now uses the same completion block: Echo output prepares its full reply
train and return result before static publication and IP identifier commit.
An independent `IcmpEchoPolicy` rejects an ICMP message above its byte cap or a
reply above its complete-train fragment cap before allocating reply storage.
Eligible replies consume one token per output fragment, so a tiny-MTU request
cannot amplify work by paying the same price as one ordinary packet. The
default is an 8-KiB ICMP message, at most 32 fragments, and a 64-fragment burst
with one credit replenished per 250 ms. Refill arithmetic, every frame, the
effect wrappers, and the result are prepared before a testable authority
boundary. Link/configuration generations, IP identification, and all three
limiter fields are revalidated; the complete effect batch is statically
published before only the precomputed limiter and identification fields are
stored. Thus failure emits no prefix of a fragment train and consumes neither
credit nor identification. Suppression commits its already-computed refill and
counter state without constructing a reply. Configuration rejects a fragment
cap larger than the burst, so every otherwise-permitted train can eventually be
sent. Terminal interface reset restores full Echo credit and its zero refill
origin while retaining the cumulative suppression diagnostic. This bounds
output allocation and rate, not the linear cost of validating the incoming
checksum.
Because [RFC 1122 section 3.2.2.6](https://www.rfc-editor.org/rfc/rfc1122#section-3.2.2.6)
requires a supported Echo request to return the same data, the implementation
does not truncate an over-cap request. It sends no reply and records a drop.
The cap is therefore an explicit constrained-device profile deviation for
otherwise-valid larger Echo messages, not full RFC 1122 Echo conformance.
Incoming port-unreachable handling similarly prepares the UDP error notification
and result before static publication, avoiding virtual callbacks and allocation
after publication. Real heap-limit Echo tests require post-assembly failure and
final-fragment-only retry with exact output/identifier checks at O1/O2; ICMP
notification publication has ordinary/fragmented deterministic coverage.
Echo output adds a reply buffer and frame train to the transient coexistence
budget. TCP and DHCP-client input now run in the same completion block. Injected
TCP open/receive and DHCP renewal failures retain the exact old tuple and allow
final-fragment-only retry; lifecycle generation prevents a DHCP configuration
commit from reattaching a detached engine. Local-unicast fragmented DHCP-server
input now invokes its prepared handler in the completion block as well. Lease,
credit and reply preparation failures preserve the earlier fragments for
final-fragment-only retry; deliberate checksum or DHCP identity rejection
releases the tuple without a lease change. The existing local-unicast fragment
admission policy is unchanged, including broadcast/zero-source restrictions.
Ordinary UDP closed-port reply failures also restore shared ICMP limiter state.
Shared accepted/replied frame results are initialized by both Stack constructors
so lazy global initialization cannot first occur after a protocol commit;
dropped results are allocated before drop accounting. These changes do not
close exhaustive consumer-handoff or provider-OOM gates: TCP and the DHCP client have
deterministic fault evidence but not an isolated real post-assembly OOM, and the
coexisting fragment/assembled/transport/output peak still needs measurement.
The DHCP-server fragment campaign adds actual post-assembly failure/retry and
post-preparation heap-exhaustion evidence at O1/O2; see
`ipv4-reassembly-ledger.md`. It is not native/device DHCP interoperability proof.
Queue references now live in a lazily grown ring bounded by the endpoint's
datagram count policy. Growth occurs only during reservation; dequeue clears
slots without compaction or allocation, and close drops the backing reference.
Empty queues retain bounded reference capacity until close, which is additional
metadata beyond payload-byte charges. Endpoint registration, reactor receive
waiters and pending errors use an internal sparse port table with allocation-free
removal. Growth prepares replacement backing before publishing an insertion;
lookup is linear in bounded high-water capacity (eight endpoints in the current
VirtualNetwork profile). Full Stack close no longer copies or shrinks a Map.
Large host drain/close counters, table model/growth-failure tests and wrapper
close/retry pressure tests cover these paths, without claiming device memory
limits, high-capacity lookup throughput or exhaustive allocator coverage.
Wrapped 1,024-datagram ring growth now has real allocator failure/retry tests
under bounded retained heap pressure. A standalone endpoint phase isolates
reservation; a Stack phase checks whole-receive rollback, exact FIFO/peer data,
global accounting and readiness edges. Only failures in the target call count,
not exceptions while preparing the pressure graph. These tests leave the ring
implementation unchanged and do not substitute synthetic pressure for a measured
whole-provider concurrency/peak-memory budget.

Multicast membership belongs to the interface plus socket subscriptions.
Joining/leaving drives IGMP/MLD state and the link multicast filter, rather
than being represented only as a socket boolean.

### ARP, NDP, DHCP, and ICMP

Neighbor caches have explicit states, deadlines, queue limits, and per-neighbor
pending-packet limits. Cache eviction must not strand timer entries or queued
frames. Gratuitous ARP/address-conflict behavior matters for existing ESP32
station and AP operation.

DHCP is a client/server state machine using the same clock and UDP core, not a
special native service. Lease time, renewal, rebinding, address conflict, and
link loss are deterministic timer events. Persistent lease hints may be a
binding policy but never part of the protocol core.

Finite T1/T2/expiry are measured from the earliest admitted REQUEST sharing
the transaction ID, not ACK arrival or the latest retry. Renewal starts a new
origin; rebinding preserves it if any renewal REQUEST was admitted. ACK/NAK
without admitted REQUEST authority is ignored. An expired grant starts a fresh
transaction without extending the old lease. Configured expiry wins before
ACK, conflict-defense or overdue-timeout handling. Stop, conflict backoff and
terminal teardown clear the origin. The field participates in the same
projected publication as other DHCP state; see `dhcp-native-ledger.md` for
regression and admission-pressure evidence.

The socket reactor checks configured lease expiry before each frame and command
and at loop entry; the timer dispatcher gives expiry priority over unrelated
due work. Each driver submission rechecks expiry without mutating the queue.
If expiry occurs while a batch is flushing, the next frame is refused and the
next normal boundary publishes loss and rejects stale queued output. Calling
joined configuration cleanup recursively inside the queue callback would
invalidate the queue's selected head, so it is explicitly prohibited. Expiry
publication failure terminalizes the reactor. Direct synchronous Stack users
remain responsible for advancing timers before their packet/socket operations.

Physical link state and IPv4 configuration state are separate. A station can
be associated while unconfigured, probing a candidate address, or configured.
DHCP is the only consumer allowed to emit and receive the pre-address
`0.0.0.0:68`/`255.255.255.255:67` exchange. It produces an immutable candidate
containing address, connected prefix, routes, DNS metadata, and lease
deadlines; the stack commits or revokes that object as one operation. Normal
sockets never inherit the client's broadcast or unconfigured-address
privilege.

One DHCP heap entry represents the earliest retransmit, offer-selection,
address-conflict-detection, T1, T2, or expiry event. Before a candidate becomes
usable, RFC 5227 probing owns that entry and emits ARP probes with sender IP
zero. Conflict sends a bounded DHCPDECLINE and enters the required backoff.

Stack-facing client input, timeout, and conflict handling executes against a
copied bounded `DhcpClient` projection. A prepared transition records the source
mutation generation and projected actions. Bound/Lost transitions join the
Stack-wide configuration plan: any address-conflict notice is first, transport
and neighbor failures follow, the configuration notification marks the address
authority change, and the adjacent ARP announcement or broadcast DECLINE is
last. Effects publish through one static reserved append before the projected
client fields, intrusive DHCP deadline, and IPv4 identification are committed.
Empty, broadcast, ARP-probe, announcement, and unicast renewal transitions use
the same prepare/validate/static-publish/commit rule without paying for the full
configuration plan. Unicast renewal snapshots the selected route and exact
neighbor authority. A reachable neighbor gets a privately built direct frame;
an absent admissible neighbor gets a detached replacement map, pending packet,
ARP request, accounting, and retry deadline. Existing incomplete/failed or
resource-rejected neighbors advance the bounded DHCP retry state without
overwriting retained work or consuming an IPv4 identification. DHCP timeouts
are inspected without popping their intrusive deadline. The deadline stays
armed throughout preparation and is replaced only by the validated commit;
failure therefore needs no fallible restoration call. Capacity is reserved for
the projected next deadline and an ARP neighbor. A winning reentrant transition
still invalidates the outer snapshot. Real O1/O2 heap-pressure tests exposed
both unsorted and missing timers in the previous pop/restore approach: even
allocation-free collection operations may need cold VM stack growth. First-arm
heap insertion also computes its target before mutation and performs movement
without nested sift/comparison calls. Rearm and removal now likewise determine
their paths before mutation, and counter increments are prepared before key or
membership changes. Actual exhaustion across sampled call depths and counter
boxing boundaries preserves the old queue; arbitrary-depth whole-Stack commit
safety and 32-bit device reruns remain separate obligations.

Renewal ACKs for the existing address remain directly Bound. A changed-address
renewal explicitly emits Lost and revokes the old address before the candidate
undergoes ACD. This conservative outage avoids associating the candidate's T1/
T2/expiry set with the old address. Retaining the old address during probing
would instead require two independent lease timer sets. The joined neighbor plan
uses exact target snapshots or an identity copy of the absent-neighbor map; a
winning reentrant neighbor creation/relearn invalidates the outer transition
without rollback. Independent review found no remaining high/medium issue in
this publication slice.
Multiple offers are retained under a small count budget and selected by a
policy that is independent of parsing. RFC 3442 routes use the same bounded
longest-prefix table as static routes and override option 3 as required.

An AP server has a separate single heap entry and a fixed pool-slot array.
Each slot carries its own logical expiry, but selecting and expiring slots is a
bounded scan, so hostile identities cannot grow a hash table or the global
heap. The server checks a new allocation with ARP before OFFER, reserves an
offer for a fixed interval without extending it for duplicate DISCOVERs, and
quarantines conflicts. OFFER/ACK delivery bypasses ordinary routing and ARP:
before address installation it is either Ethernet-direct to `chaddr` or a
link/IP broadcast. Client/server roles reserve UDP/68 and UDP/67 respectively
and are mutually exclusive on one stack instance. Server address changes
require stopping the server first so leases cannot silently outlive their
subnet identity.

ICMP errors must quote and demultiplex the triggering packet carefully. Rate
limit generated errors. IPv6 makes ICMPv6 part of core IP operation, not an
optional ping feature.

TCP ICMP handling remains nonterminal. The outer message checksum, quoted IPv4
structure/checksum and local source are validated before transport lookup. A
full TCB matches only its exact local/remote tuple and an exact start sequence
belonging to a still-unacknowledged flight that the lower link has actually
admitted. A matching Destination Unreachable, Time Exceeded, or Parameter
Problem emits `TcpNetworkErrorEffect`; it never closes the TCB. State and
association are revalidated after preparation so a reentrant ACK or tuple
replacement suppresses stale publication. Source Quench remains inert.

"Validated" applies to association, not authenticity. ICMPv4 is not
cryptographically authenticated and an on-path sender can forge it. TCP output
therefore uses DF and records an exact lower-layer-admitted proof on its owning
flight: IPv4 identification and total length plus the actual emitted sequence
start/end. A type-3/code-4 quote can install a downward-only pending PMTU
candidate only when that complete proof still matches, the quoted packet is an
exact 20-byte, DF-only, unfragmented IPv4 shape, the reported value is below
both the current PMTU and quoted packet length, and it is at least the
administrator's `minimum-path-mtu`. A zero RFC 1191 field selects the next lower
legacy plateau. The typed event still exposes only the syntactic, untrusted
field and consumers must not apply it themselves.

Installing a candidate does not change MSS, congestion, the existing RTO, or
emit more traffic. Exact wire-attempt identity is an admission condition, not
persistent TCB state: after publication the candidate is bound to the admitted
range's end sequence. A later admitted fast/NewReno/persist attempt
may replace that flight's latest IPv4 identification and length without losing
the candidate. A partial ACK, including one-byte persist-probe progress, does
not prove the original datagram fit. ACK through the quoted range's end clears
the candidate before that sequence can name different work. Only the first
ordinary RTO of the remaining logical flight confirms loss and
applies it: the sender reduces SMSS/Reno state, then retransmits a prefix capped
at `PMTU - 40`. The logical
flight and its payload slices remain the sole owners; partial ACK processing
advances through further capped retransmissions without copying or eagerly
splitting the retained payload. Candidate publication is prepared before the
caller effect batch, revalidated after the reentry hook, statically appended,
and committed by direct field stores. Fault and reentry tests keep both state
and caller effects transactional. This is intentionally only downward IPv4
PMTU discovery. Route-MTU changes, upward probing/aging, cached per-destination
PMTU, black-hole fallback, and RFC 4821/8899 PLPMTUD remain follow-up work. A
focused regression covers exact publication followed by admission of a fast
retransmission with a new IPv4 identity and subsequent RTO application. A
second regression admits and ACKs a one-byte persist probe, reopens the window,
and proves that the retained claim still caps the remaining flight at its RTO.
Compact passive `SYN-RECEIVED` entries have no `TcpConnection` object and are
therefore outside the typed-effect path. They instead retain the latest
validated type, code, and syntactic MTU in one packed small integer. Matching
requires the exact local/remote address and port tuple, the entry ISS, and at
least one admitted output with that start sequence; a retransmission awaiting
admission remains eligible only because an earlier SYN-ACK copy was admitted.
The minimum eight-byte TCP quote does not include flags, so it cannot distinguish
that SYN-ACK from another emitted packet with the same tuple and sequence. Such
an alias can only update the same nonterminal diagnostic word. The stack
revalidates exact entry identity after the testable hook, so eviction or
same-value replacement cannot write through stale authority. Repeated reports
overwrite the same word, and promotion/removal discards it. The latch never
aborts, emits a listener event, changes a deadline/retry counter, or influences
MSS/PMTU.

Direct Stack/raw-link callbacks can observe full-TCB advisories;
`VirtualNetwork` consumes them because the portable socket API has no
nonterminal network-error surface. Public delivery and RFC 4884 extension
parsing remain explicit follow-up work rather than reasons to weaken the
non-abort rule. Shared Linux TAP scenarios independently quote an admitted
compact SYN-ACK, admitted ordinary data, and a DF 340-byte packet whose 300-byte
claim takes effect only as a 260-byte-payload RTO retransmission.

## Native link integration

### The narrow shim

The native component should do only work that cannot safely be done in Toit:

- register/unregister driver callbacks;
- retain and release driver RX buffers;
- enqueue RX leases and link-state events without blocking the driver task;
- submit owned TX buffers and report completion/backpressure;
- expose MAC, MTU, and multicast-filter operations;
- wake a Toit resource state.

It must not parse IP, own sockets, allocate protocol control blocks, implement
timeouts, or call into the moving heap asynchronously. Its queues are bounded,
and overflow has a defined drop counter. Teardown waits for or invalidates all
outstanding leases before destroying driver state.

The Toit wrapper must also respect task-level close races. Monitor methods can
yield on unlock even when they never await a condition. A native resource
captured before clearing notification bits must therefore be revalidated
after that monitor call, before entering a read or write primitive. Closure
returns the link API's terminal result (null receive or `LINK_CLOSED` transmit),
while cancellation, deadlines and genuine driver failures retain their own
semantics. The raw-Wi-Fi hardware reproduction and deterministic TAP read/write
tests both found this boundary; see `raw-wifi-ledger.md` and
`tcp-memory-ledger.md`. The check adds no persistent ownership or native buffer.

### ESP-IDF feasibility

Espressif's current ESP-NETIF developer manual explicitly describes custom
TCP/IP stacks and builds without lwIP. The existing Wi-Fi glue registers an RX
callback, exposes `esp_wifi_internal_tx`, and frees opaque RX handles. Its lwIP
adapter already wraps a Wi-Fi RX buffer in a custom pbuf and returns it only
when the last reference is freed. This is strong evidence that leased RX is
technically possible.

There are two integration choices:

- use the supported custom ESP-NETIF stack seam, implementing the necessary
  glue expected by Wi-Fi, Ethernet, DHCP/address events, and builds without
  lwIP;
- bind the Wi-Fi/Ethernet I/O layer directly, which is smaller but depends on
  `esp_private` APIs and therefore carries an ESP-IDF upgrade burden.

The direct Wi-Fi binding is the implemented feasibility path because it is the
smallest way to prove that the Toit stack can own packet flow without
ESP-NETIF. The supported custom-stack seam remains preferable if it does not
force a duplicate BSD socket implementation, and Ethernet should use its
public input-path/transmit APIs. The Toit stack already owns the application
socket API, so a requirement to emulate BSD calls solely for ESP-NETIF would
be a warning sign. Station RX/TX, AP RX/TX, and repeated teardown now work on
hardware. Bounded drop-newest behavior has also been exercised under a short
receive-pool saturation test, and one station disconnect/reassociate cycle
preserved a UDP endpoint while invalidating ARP state. Startup while the AP was
absent and capped retry/backoff have also passed focused hardware tests.
Repeated reconnect, prolonged saturation, Ethernet, and sustained load remain
explicit acceptance work—not assumptions inferred from short runs.

TX-by-reference also needs validation per chip/configuration. If the driver
copies, the architecture still wins above the driver, but the performance
model must count that unavoidable copy honestly.

### Host and test links

A host TAP link should carry Ethernet frames and exercise the identical ARP/IP
path as ESP32. A pure virtual link connects two stack instances or a stack and
a scripted peer in one Toit process. It supports deterministic delay, loss,
duplication, corruption, reordering, MTU changes, and queue exhaustion.

PCAP capture/replay belongs at `RawLink`, so it observes exactly what the core
receives and emits. Replay must be able to use recorded timestamps or a manual
clock.

Linux should be a first-class execution target for the stack, not merely the
machine that cross-compiles ESP32 firmware. The pure core has no ESP-specific
dependency, and three host modes cover different test needs:

1. **In-process `VirtualLink`:** connect two stack instances or a stack and a
   scripted peer entirely in Toit. This requires no privileges, uses a manual
   clock and seeded entropy, and is the default for deterministic unit tests,
   fuzzing, exhaustive timer tests, and ordinary CI.
2. **Linux `TapLink`:** connect `RawLink` to an `IFF_TAP | IFF_NO_PI` file
   descriptor. The stack receives real Ethernet frames and exercises its own
   ARP, IP, ICMP, UDP, and TCP against the Linux kernel, another process, a
   namespace, a bridge, or a physical network. This is the main integration,
   packetdrill, PCAP, and interoperability mode.
3. **PCAP/replay link:** feed recorded or generated frames without creating a
   host interface. It is useful for regressions, corpus fuzzing, and failures
   captured from hardware, while remaining unprivileged and hermetic.

The repository already contains evidence that the TAP approach fits the VM.
When built with `USE_LWIP`, the Linux VM installs an lwIP event source and
[`tapif_toit.cc`](../src/third_party/lwip_on_linux/tapif_toit.cc) opens
`/dev/net/tun`, requests a TAP device, reads complete Ethernet frames, and
writes transmitted frames. That path currently copies through a 1518-byte C
stack buffer and lwIP pbufs. Reuse the file-descriptor readiness and lifecycle
pattern, but replace its lwIP types and thread with the narrow owned-frame
`RawLink` binding.

Creating or attaching a TAP device normally requires `CAP_NET_ADMIN` unless a
persistent device has already been created and assigned to the user. Keep that
authority in a small setup helper; the Toit VM and tests should then run
unprivileged. Put integration topologies in a dedicated Linux network
namespace so their devices, routes, firewall rules, ports, and packet faults
cannot interfere with the developer's host networking. A veth pair or bridge
can connect that namespace to the TAP peer. Internet access through host NAT
is optional; conformance tests should default to a closed topology.

Do not replace normal Linux networking globally. The existing
[`tcp_linux.cc`](../src/resources/tcp_linux.cc) and
[`udp_linux.cc`](../src/resources/udp_linux.cc) use kernel sockets and should
remain the default for ordinary host applications. Tests and experiments
explicitly select a Toit-stack `NetworkService` backed by `VirtualLink` or
`TapLink`. This permits the same public `net` tests to run against three
backends—Linux kernel sockets, lwIP while retained, and the new Toit stack—and
makes differential failures straightforward to isolate.

Linux execution is more than convenience. Host sanitizers can exercise the
small native link/crypto boundary, while the Toit core can run long randomized
traces much faster than on a board. `tcpdump`/Wireshark, packetdrill, Linux
traffic control, network namespaces, and independent kernel TCP peers provide
observability and fault injection that are difficult to reproduce on ESP32.
Hardware-in-the-loop remains necessary for Wi-Fi buffer ownership, scheduler,
GC, memory, and timing claims; Linux cannot validate those target-specific
properties.

## Service and socket API

Keep the public `net` interfaces compatible. Internally, extend the network
service minor version where useful rather than exposing protocol internals.

Each remote socket is a `ServiceResource` tied to one client. The provider
tracks readable, writable, connecting, peer-closed, locally-closed, and error
state. Resource notifications are edge hints; clients always recheck state so
coalesced or lost duplicate notifications are harmless.

Terminal interface notification is a completed transition, not a request to
close the failed reactor again. The Wi-Fi network owner releases its radio
before notifying the module; the module clears only the matching network and
notifies its resources without reclosing it. Explicit close still reports the
saved reactor failure. This avoids propagating an already-handled link/OOM
failure through a close callback into the critical provider's task. The
deterministic provider regression covers shared clients, falsy terminal causes
and successor acquisition. Bounded physical Wi-Fi reuse after application TLS
allocation failure passes both classic role assignments. A real AP-radio
fixture also passes injected terminal poll causes with shared clients and
successor acquisition on both revisions. Exhausted-allocator qualification in
the critical boot provider remains separate from those injected OOM strings.
The later RX-pool comparison also observes an actual provider stack-growth OOM
and successful Wi-Fi reuse in one classic assignment; exhaustive pressure
coverage remains open.

The boot provider uses eight 1,536-byte raw frame slots, keeping its 1,500-byte
MTU and room for link headers. With the current 4-KiB-page allocator, their
12,288-byte backing avoids the fourth page consumed by eight 1,600-byte slots.
The general raw-link API default remains unchanged. This bounded storage saving
does not substitute for aggregate managed/native/TLS peak qualification.

TLS owns both session streams and the underlying TCP socket. Full socket close
must attempt transport release even if session cleanup throws. Session close
detaches both streams and symmetric state before external close callbacks and
attempts both directions through `try/finally`; a reader failure cannot strand
the writer. Cleanup errors remain observable under ordinary finally semantics.

The proxy performs blocking RPC reads. For TCP writes larger than 2048
bytes the client checks available memory before encoding the request.
It sends up to 4096 bytes per RPC when at least 56 KiB is free with a
contiguous block of at least 32 KiB. Otherwise it keeps the 2048-byte cap.
The client uses an instantaneous sample because the RPC argument needs
space before the provider can check its own send budget. A partial write
still returns only the accepted byte count. UDP keeps the original limit.

### Further improvements to the stack-facing service

- Nonblocking `try-read(max)` and `try-write(data)` operations
- Readiness notifications and generation counters
- Batched reads and writes where this reduces RPC overhead
- Explicit owned-buffer transfer for zero-copy capable callers
- Socket statistics and buffer-limit controls
- Stable close, half-close and error behavior if either process dies

Old clients can implement blocking operations as “try, wait for readiness,
retry”. No provider task then has to remain blocked for every outstanding
application read.

Received external buffers can cross an RPC by ownership transfer. Small
internal byte arrays and byte-array slices are copied by the current message
encoder, while an external byte array is moved and the sender is neutered.
That implementation fact should be captured in performance tests and in the
owned-buffer API contract.

## TLS-aware secure transport

### Boundary and recommendation

TLS over TCP remains a separate secure-transport layer. TCP supplies a
reliable ordered byte stream; it must not parse TLS records, hold traffic
keys, or make handshake decisions. The two layers nevertheless need a private
buffer interface. Treating TLS as an ordinary application that reads one new
byte array and writes another preserves avoidable queues and copies.

There is a useful, narrower native security boundary than “all of TLS”. Put
record and handshake framing, extension parsing, transcript state, negotiation,
certificate DER parsing, path-policy decisions, hostname verification, quotas,
and object lifetimes in bounds-checked Toit. Keep cryptographic mechanisms that
must be constant-time—ECDHE, signature verification, AEAD, hash/HMAC/HKDF where
secret-dependent implementation behavior matters, the CSPRNG, and eventually
ML-KEM—behind small, typed, independently tested native primitives. Do not
implement new cryptographic arithmetic in Toit.

This split can be a real security improvement. Network-controlled offsets and
lengths no longer become native pointer arithmetic; parsers have explicit
cursors and budgets; allocation is visible to the managed runtime; and parser
objects can be collected after their last use. It is not sufficient by itself.
TLS and PKIX also fail through logic errors, ambiguous encodings, transcript
mistakes, incorrect state transitions, and bad policy. Production enablement
therefore still requires differential testing against maintained TLS and PKIX
implementations, an independent review, and an owned vulnerability-response
process. A mature native backend should remain an oracle and fallback while the
Toit path earns that confidence.

The preferred cheap, generally interoperable handshake is **TLS 1.3 session
resumption using a ticket and `psk_dhe_ke`, without 0-RTT application data**.
It avoids retransmitting and reparsing the certificate chain and avoids a new
certificate signature while retaining forward secrecy through a fresh
ephemeral key exchange. A rejected or expired ticket must fall back to a full
verified handshake on the same API. The current TLS 1.2 Toit resume path does
not have that fallback and should not define the new behavior.

For a closed device-to-cloud system, a unique, high-entropy, externally
provisioned PSK with TLS 1.3 `psk_dhe_ke` can avoid X.509 entirely. This is an
optional deployment profile, not the default Internet profile. Each PSK must
be unique to a client/server pair, contain at least 128 bits of entropy, be
bound to its identities and protocol context, and preferably use the
[RFC 9258 PSK importer](https://www.rfc-editor.org/rfc/rfc9258.html). A human
password, fleet-wide secret, trust-on-first-use secret, or the same raw key
reused across TLS versions is not an acceptable substitute.

### Full initial TLS 1.3 connection

The proposal is not resume-only. The cheap public-Web initial path is a full
TLS 1.3 client handshake whose protocol engine is in Toit and whose arithmetic
uses the narrow native primitives above:

1. Emit a bounded `ClientHello` containing SNI, TLS 1.3, supported signature
   schemes, one or two supported groups and a key share, ALPN, and an optional
   record-size limit.
2. Parse `ServerHello`, validate its selection, perform ECDHE, and derive the
   handshake traffic secrets. If the server sends `HelloRetryRequest`, allow
   exactly the state transition and second `ClientHello` specified by TLS 1.3.
3. Incrementally decrypt and parse `EncryptedExtensions`, `Certificate`,
   `CertificateVerify`, and `Finished`. Stream every encoded handshake byte
   through the transcript hash; never reconstruct a synthetic contiguous
   handshake merely for hashing.
4. Validate the certificate path, leaf identity, time, usage, and selected
   signature scheme before accepting the server `Finished`. Send the client
   `Finished`, install application traffic keys, and release the handshake
   arena.
5. Accept bounded `NewSessionTicket` messages into a protected cache so later
   connections can use the cheaper `psk_dhe_ke` path.

When the first `ClientHello` contains an acceptable key share, this is a
one-round-trip handshake. There is no safe public-Web shortcut around the fresh
key agreement and authenticated server identity. External PSKs could be
cheaper, but an ordinary Cloudflare visitor connection does not expose a
per-customer arbitrary external-PSK or raw-public-key TLS profile. Keeping a
successfully authenticated TCP/TLS connection alive is cheaper than any new
handshake and should be the first application-level optimization.

For a Cloudflare-backed hostname controlled by the deployment, a practical
minimum initial profile is TLS 1.3, X25519, an ECDSA server certificate, ECDSA
P-256/SHA-256 verification, and `TLS_AES_128_GCM_SHA256`. Cloudflare currently
supports TLS 1.3 and its three standard TLS 1.3 record suites, and its free
Universal SSL zones currently receive ECDSA certificates. A general Cloudflare
client must not assume that exact certificate forever: paid/custom zones and
certificate rotations can select RSA, so RSA-PSS verification is a compatibility
fallback unless the controlled hostname's certificate policy and continuous
interop tests guarantee ECDSA. The profile also needs a bounded, updateable set
of trust anchors covering Cloudflare's current issuers; pinning a transient
leaf, intermediate, or CA set without a rotation mechanism is not acceptable.

With that profile, a Cloudflare-backed HTTPS exchange can stay in Toit at the
protocol level: Toit DNS/IP/TCP, a Toit TLS 1.3 parser and state machine, and the
Toit HTTP client. The only native calls are narrow cryptographic and platform
primitives. Advertise `http/1.1` in ALPN for the smallest useful HTTPS profile;
HTTP/2 is a separate, optional Toit protocol implementation and should not be a
precondition for this work.

Cloudflare also supports the hybrid `X25519MLKEM768` group for visitor TLS 1.3.
Classical X25519 remains interoperable today, but the design must use
variable-sized key-share objects and algorithm-specific budgets rather than
assuming every share is 32 bytes. Hybrid post-quantum key exchange is a
separate measured profile: it adds wire and workspace cost, but may be the
right security choice for long-lived confidential data. It must not be silently
disabled after being selected or implemented as an untested parser special
case.

The full handshake can still be substantially cheaper than the current path.
Parse each strict-DER certificate from the segmented input, hash the exact
`tbsCertificate` bytes as they pass, retain compact facts and the public key
rather than a native object graph, validate a link as soon as its issuer is
available, and discard it at its last safe use. Keep trust anchors as DER in
flash, cap chain bytes/count/depth and extension counts, and allocate ECDHE,
signature, and certificate workspaces from a handshake arena released after
`Finished`. Exact peak RAM is a benchmark result, not something the architecture
can promise in advance; the server-supplied chain will often dominate it.

### Compact interoperability profiles

Profiles restrict configuration; they are not separate protocol
implementations. Algorithm agility remains available through a maintained
profile update, while each deployed profile has a small, testable negotiation
surface.

| Profile | Authentication and handshake | Algorithms to retain | Use |
| --- | --- | --- | --- |
| Public Internet, resumed | TLS 1.3 ticket PSK with `psk_dhe_ke`; automatic full-handshake fallback | `TLS_AES_128_GCM_SHA256`; P-256 and X25519 key shares; retain ChaCha20-Poly1305 where useful | Default cheap reconnect |
| Public Internet, initial | TLS 1.3 ECDHE and verified X.509 chain | AES-128-GCM/SHA-256 baseline; P-256 and X25519; ECDSA P-256 or RSA-PSS for CertificateVerify, plus allowed RSA-PSS/PKCS#1 or ECDSA chain signatures | First contact and recovery |
| Controlled Cloudflare edge | Same full initial path, then ticket resumption; certificate and trust-anchor profile monitored continuously | Prefer X25519, ECDSA P-256, and AES-128-GCM/SHA-256; retain RSA-PSS fallback unless the deployed certificate policy excludes it; optional measured X25519MLKEM768 profile | Small public-HTTPS client profile |
| Managed device cloud | Unique external PSK with `psk_dhe_ke`; no certificates | AES-128-GCM/SHA-256 and one measured ECDHE group | Lowest-memory mutually authenticated deployment |
| Controlled pinned endpoint | Raw public key where both peers support RFC 7250, otherwise a deliberately short pinned chain | Same record and key-exchange algorithms as above | PKI-free deployments that cannot provision a symmetric secret |

TLS 1.3 requires `TLS_AES_128_GCM_SHA256` in a general implementation and
requires P-256 key exchange support; X25519 and ChaCha20-Poly1305 are important
additional compatibility choices. The preferred group on a particular ESP32
family should be selected by measurements of its supported hardware path, not
by a universal source-level constant. AES-128-GCM is the natural first record
cipher because current ESP-IDF configurations already enable AES acceleration,
but the benchmark must include CPU time, energy, temporary RAM, and
side-channel properties.

Do not use TLS 1.3 `psk_ke` merely to save the ephemeral-key allocation: it
loses forward secrecy. Do not enable 0-RTT by default. Early data can be
replayed and is not forward secret; it is unsuitable for device commands,
actuation, enrollment, writes, or any operation that is not explicitly and
provably replay-safe. Ordinary 1-RTT resumption gives most of the memory
benefit without creating an application-wide anti-replay contract.

Certificate pinning by itself does not save the cost of receiving and parsing
a server-supplied chain. A controlled server must send a short chain, use raw
public keys, or use PSK authentication for that saving to be dependable.
Certificate compression can reduce radio bytes and latency, but it does not
necessarily reduce peak RAM: the decompressed size must be bounded and the
chain must still be validated. It is a secondary, measured optimization.

### What the current implementation tells us

The current code is already a useful experiment:

- ESP builds reserve Mbed TLS plaintext capacities of 7800 bytes inbound and
  3700 bytes outbound, before record overhead and other handshake objects;
- each `MbedTlsSocket` adds a 1500-byte native outgoing staging buffer;
- `take_outgoing` allocates a Toit byte array and copies that staging buffer;
- incoming external arrays can be ownership-transferred into the TLS
  resource, but the Mbed TLS receive callback then copies into Mbed TLS's
  record buffer;
- handshake-message defragmentation can allocate a synthetic complete record;
- ESP32-family defaults enable ESP-IDF dynamic TLS buffers, do not retain the
  peer certificate, do not free TLS configuration data dynamically, and keep
  TLS 1.3 disabled;
- FreeRTOS already limits full handshakes to one at a time;
- after a TLS 1.2 handshake, supported AES-GCM and ChaCha20-Poly1305 sessions
  can export traffic state and use the Toit record layer; saved state can also
  drive a custom abbreviated TLS 1.2 handshake.

The dynamic-buffer certificate regression is fixed. The IDF setup wrapper
tested the obsolete `MBEDTLS_SSL_ECP_RESTARTABLE` macro instead of
`MBEDTLS_SSL_ECP_RESTARTABLE_ENABLED`, leaving the restart verifier's
`parent_is_trusted` at zero instead of its required -1 sentinel. This skipped
trusted-parent lookup. A fixture using actual IDF setup and verification code
rejects the trusted certificate before the guard fix and passes afterward,
including repeated crypto yields and hostname/root rejection controls.
Both peer-retention modes pass; standalone ASAN with leak detection also passes.
Fresh streaming transfers pass both classic board assignments with production
crypto defaults. Buffered handshakes pass but transfer still exhausts native
memory: about 8 KiB free, largest block 3 KiB at failure. No verification bypass
or production configuration rollback has been applied. This is bounded
interoperability evidence, not full TLS memory or device lifetime qualification.

Three independent TLS lifetime defects have been fixed. Managed failure
cleanup now closes the native socket and releases its handshake token before
destroying the TLS group; ASAN and a negative native oracle reproduce the old
use-after-free and accept the new order. The native worker/socket teardown race
is likewise fixed and has a controlled process-destruction regression.
Admitted and queued handshake tokens are now registered with their resource
group, so group/process destruction restores global admission capacity. Token
admission, queued cancellation, destruction and FIFO handoff use the TLS
event-source mutex; notification completes under that same lock before another
owner can delete the promoted waiter. This must not nest with `OS::tls_mutex`
(both are level 1). Managed code acquires its token before creating the socket,
so reverse registration order tears down the socket before its admitted token.
Host ownership and concurrent-teardown tests cover this fix; fresh device
qualification remains required. See the [consumer ledger](tcpip-consumer-ledger.md).

That last item is the source of possible confusion: today's hand-written Toit
path is resume-oriented. [`lib/tls/session.toit`](../lib/tls/session.toit)
implements a TLS 1.2 abbreviated handshake and symmetric record path, but falls
back by asking its caller to retry a full handshake through Mbed TLS. It is not
a Toit implementation of the initial certificate-authenticated handshake.

Nor is the current public X.509 API a Toit parser. The small wrapper in
[`lib/net/x509.toit`](../lib/net/x509.toit) calls primitives whose implementation
in [`src/resources/x509.cc`](../src/resources/x509.cc) invokes Mbed TLS's X.509
parser, and it exposes only the subject Common Name. The current EC API exposes
native-backed NIST-curve ECDH/ECDSA, AES-GCM and ChaCha are native-backed, and
the RSA API does not expose a clearly specified RSA-PSS verification operation.
A full TLS 1.3 prototype therefore needs, at minimum, a precise X25519 primitive,
RSA-PSS verification for general Web compatibility, an explicit incremental
hash interface over segments, and strict secret-handle/lifetime contracts. The
Toit SHA/HMAC/HKDF implementations are reusable only after side-channel and
allocation review for their exact secret-bearing uses.

The configured record capacities alone are about 11.5 KiB per Mbed TLS
connection, plus the 1.5 KiB staging buffer. That is not the complete peak:
certificate objects, handshake reassembly, bignums/ECC state, transcript
hashes, TCP queues, RPC arrays, and allocator overhead overlap. Espressif's
current documentation reports roughly 42 KiB peak for its example with the
default configuration and roughly 22 KiB with dynamic TLS buffers and
credential data released; those figures are evidence that lifetimes matter,
not a prediction for Toit's build. Add allocation tags and measure a complete
timeline before choosing fixed budgets.

The current hybrid implementation proves that Toit can own record state and
that resumption produces a large practical win. It does not prove that a
custom TLS implementation is safe. The hand-written TLS 1.2 abbreviated
handshake, transcript calculation, record framing, nonce accounting, and
serialized master secret are security-critical and should receive a focused
review. New TLS 1.3 work should not extend that code by analogy.

The bundled ESP-IDF uses Mbed TLS 3.6.3. Current PSK modes are disabled, so the
TLS 1.2 ECDHE-PSK path is not presently selected. It must not be enabled on
that version: Mbed TLS reports a high-severity client buffer overflow in that
path through 3.6.6. Any PSK or TLS 1.3 experiment starts from a supported,
patched library release and a review of all relevant security advisories, not
from flipping the existing configuration switches.

There is also no reason to expect that simply enabling TLS 1.3 in the current
ESP-IDF snapshot will reduce RAM. Its Kconfig requires retention of the peer
certificate for TLS 1.3 and declares the ESP dynamic-buffer feature
incompatible with TLS 1.3. Evaluate a current supported Mbed TLS/ESP-IDF
combination, its record-size-limit support, and its actual allocation timeline
as one unit.

### Secure-stream buffer contract

Use a pull/push engine rather than `read -> ByteArray` and `write(ByteArray)`
between TCP and TLS. The conceptual interface is:

```text
TLS engine                         TCP stream
  request encrypted input  <----  peek owned byte segments
  consume exactly N bytes  ---->  release TCP receive storage
  reserve ciphertext space ---->  obtain owned send segments
  commit ciphertext bytes  ---->  enqueue with TCP backpressure

  emit verified plaintext  ---->  application-owned chunks
  consume plaintext        <----  application backpressure
```

TCP segments and TLS records are unrelated. TLS must handle a record header
or body split at every possible byte and several records in one TCP chunk.
The adapter uses cursors over a chain; it never concatenates simply to obtain
contiguity. An Mbed TLS backend may still require one copy into its record
buffer, but it should consume directly from the TCP chain and emit directly
into a TCP-owned output chunk, eliminating the intermediate 1500-byte staging
copy and duplicate RPC arrays. A future backend can authenticate/decrypt over
segments in place.

Authenticated plaintext must not become visible until its record tag has
verified. In-place decryption is acceptable only while the chunk is exclusively
owned and quarantined from the application until verification succeeds. On a
bad tag, all tentative plaintext is destroyed and the connection fails.

The adapter obeys both layers' backpressure. It does not pull encrypted bytes
when the authenticated plaintext budget is full, and it does not accept more
application plaintext when TCP cannot reserve ciphertext capacity. TLS
handshake traffic has a small reserved control budget so a full application
queue cannot deadlock an alert, Finished, or KeyUpdate.

TLS should normally execute in the application process that owns the socket,
keeping credentials and plaintext out of the privileged network-provider
process. Ownership-transferred encrypted chunks make that isolation affordable.
A dedicated secure-transport service can be considered for a high-connection
server, but should not be folded into the TCP reactor: certificate parsing and
asymmetric crypto must not stall packet ACKs and timers.

This is the extent to which the TCP/IP architecture is affected by a future
Toit TLS implementation. Its stream API must expose segmented owned input,
precise consumption, bounded output reservation, backpressure, cancellation,
and a reliable monotonic deadline source. It must not know TLS message types or
size its buffers around TLS records. The same TLS engine can then run over the
Toit TCP stack on ESP and Linux, while Linux can additionally run it over kernel
sockets for fast TLS-only differential testing. End-to-end public-Internet
testing through a TAP-backed Toit stack is also possible once the isolated
namespace has opt-in routing/NAT; ordinary conformance tests remain offline.

### Memory and secret lifetimes

Account a secure connection in four separately bounded classes:

1. **Persistent connection state:** negotiated parameters, sequence numbers,
   traffic-secret handles, small partial headers, and TCP/TLS queue metadata.
2. **Record storage:** ciphertext awaiting authentication, verified plaintext,
   and reserved outbound chunks. The negotiated record-size limit and local
   queue policy bound these independently.
3. **Handshake arena:** transcript state, ClientHello/ServerHello fields,
   ECDHE state, certificate-chain parsing, signature workspace, and temporary
   outputs. The whole arena is released when Finished is verified or the
   handshake aborts.
4. **Credential and resumption store:** flash-backed trust anchors, private-key
   handles, external PSKs, and a small bounded ticket cache shared where the
   security policy permits.

Advertise and enforce the RFC 8449 `record_size_limit` extension. A 2 KiB or
4 KiB product default is a sensible experiment, not a hard-coded conclusion;
the peer must negotiate and honor it. The limit is per direction and distinct
from TCP MSS. A backend still needs a deliberately bounded strategy for a
large Certificate handshake message spanning multiple records: incremental
parse and verify is preferred to concatenating the entire chain.

For X.509, keep trust anchors as DER in flash and parse only candidate roots,
as the current root callback already attempts. A strict Toit DER parser should
be an intentional PKIX component, not an ad hoc TLS helper: reject BER features
and non-minimal encodings, duplicate extensions, trailing data, unknown critical
extensions, excessive nesting, and every length/count beyond policy. Process
the peer chain incrementally, retain only the fields needed to verify the next
link and the leaf identity, and release certificate and signature workspaces at
the last safe point.

The validator must implement RFC 5280 path building/validation and algorithm
constraints, including Basic Constraints, path length, Key Usage/EKU, Name
Constraints, signature parameters, issuer/subject matching, validity, and trust
anchor policy. HTTPS identity follows RFC 9525: match the reference DNS identity
against `dNSName` subjectAltName entries with its wildcard and IDNA rules; do not
fall back to the subject Common Name. That policy work is security-critical even
when every byte access is memory-safe.

Secret bytes need a different representation from ordinary movable
`ByteArray` values. Use opaque native `SecretHandle`s with explicit destroy,
zeroization, no string conversion, no serialization by default, and no trace
or crash-dump exposure. The cryptographic backend consumes handles or
short-lived guarded views. A moving GC can relocate and copy ordinary objects,
so “drop the Toit reference” is not a reliable secret-erasure mechanism.

Session tickets and saved sessions contain authentication key material. Cache
only a bounded number per `(server identity, port, ALPN, trust policy)`; attach
creation/expiry time and backend/configuration version; discard on clock
uncertainty, trust-policy change, failed authentication, firmware downgrade,
or incompatible upgrade. Persistent state must have both confidentiality and
integrity protection, preferably hardware-bound AEAD. Treat it as an
evictable cache, never as the only way to connect.

### Server and client threat models

An Internet-facing server is more exposed to unauthenticated fan-out: many
peers can complete TCP and then consume ClientHello parsing, handshake slots,
ECDHE work, ticket lookups, output buffers, and deadlines. Apply a small
pre-authentication byte/state budget, strict ClientHello limits, per-source
and global handshake quotas, a short deadline, bounded PSK lookup work, and
fair scheduling. Stateless encrypted tickets avoid a large server-side
session cache, but ticket-encryption keys need rotation and compromise limits.
Never try every binder or credential offered by an attacker.

The client is not safe merely because it initiated the connection. A malicious
server, DNS/routing attacker, captive portal, or man-in-the-middle controls
record fragmentation, extensions, certificate lengths and ASN.1, signatures,
alerts, ticket contents, and timing. The same allocation, parser, and CPU
budgets apply. Authentication must fail closed; hostname/SNI, ALPN, time,
extended key usage, name constraints, and trust-anchor policy must not be
weakened to save memory.

### TLS, QUIC, and the meaning of “merged”

TLS-over-TCP has not merged with TCP. TLS 1.3 shortened and simplified the
handshake, but it still supplies records over an ordered TCP stream. QUIC is
the important exception: it uses the TLS 1.3 handshake and key schedule, while
QUIC itself provides reliable handshake streams and packet protection instead
of TLS application-data records. Implementing QUIC would therefore be a new
UDP transport, congestion controller, loss-recovery engine, and TLS handshake
integration—not a cheaper mode of this TCP stack.

Keep the internal TLS design separable into a handshake engine and a record
protector. The handshake side consumes/emits handshake bytes and reports
traffic-secret transitions; the TCP binding installs those secrets into the
TLS record protector. A future QUIC binding could install them into QUIC
packet protection. This is a useful seam and matches picotls's direct
handshake-message API, but it is not a reason to add QUIC complexity now.

### TLS verification bar

TLS changes require a security test program beyond ordinary socket tests:

- reproduce all applicable full, resumed, PSK-DHE, HelloRetryRequest, and
  client-authentication intermediate values from RFC 8448;
- split every handshake and record at every byte boundary and test coalescing,
  truncation, duplication, malformed lengths, unknown extensions, oversized
  identities/chains, invalid binders, bad Finished values, bad tags, KeyUpdate,
  alerts, and close races;
- differentially compare transcripts, secrets, alerts, and acceptance with a
  pinned maintained TLS implementation;
- interoperate in both roles with current Mbed TLS, OpenSSL/BoringSSL,
  wolfSSL, and at least one independent TLS 1.3 implementation;
- run Mbed TLS's own suites, `tlsfuzzer`, protocol-aware fuzzing, generic
  coverage fuzzing, sanitizers on the host, allocation-failure injection, and
  Project Wycheproof vectors for every exposed primitive wrapper;
- run the Toit certificate parser/validator against C2SP's X.509 Limbo and NIST
  PKITS, plus a differential corpus evaluated by at least two independent PKIX
  validators; fuzz every truncation, nesting, length, integer, OID, duplicate
  extension, name, constraint, and chain-order boundary;
- continuously connect to a controlled Cloudflare test hostname from the Linux
  and device builds, retaining negotiated parameters and certificate-chain
  metadata so planned and unplanned certificate rotations are visible;
- test full and resumed handshakes under exact memory budgets, forced GC,
  ticket rejection, hostile servers, connection floods, and simultaneous
  timer expiry; assert that all temporary bytes and secret handles return to
  baseline on every exit;
- continuously test supported dependency versions against published security
  advisories and keep a software bill of materials;
- obtain independent cryptographic/protocol review before enabling a new
  backend in production, and repeat targeted review after state-machine,
  transcript, credential-validation, or secret-storage changes.

No debug switch may bypass peer verification in a production build. Test-only
cipher suites, deterministic entropy, key logging, and plaintext tracing must
be compile-time or capability isolated so application input cannot enable
them.

## Security and robustness invariants

The network is an untrusted allocator and state-machine input. The following
are design invariants, not optional hardening:

- validate before allocating or mutating durable state;
- no unchecked packet offset or length arithmetic;
- no exception from malformed input escapes the reactor boundary;
- all peer-driven queues have byte and entry quotas;
- all retained objects have a visible owner and release path;
- all timers are canceled or transferred when their owner changes lifecycle;
- lookup hashes use per-boot randomization;
- TCP ISNs and ephemeral-port choices use cryptographic entropy;
- ICMP, RST, neighbor discovery, and multicast responses are rate limited;
- duplicate, overlapping, reordered, and wrapped sequence ranges are handled
  deterministically;
- a client process cannot observe or close another client's sockets;
- tracing is bounded and redacts payloads by default;
- debug assertions diagnose internal bugs, while wire errors increment drop
  counters and continue.

Algorithmic denial of service deserves dedicated tests: SYN floods, tiny
fragments, sparse reassembly, huge option chains, ACK storms, zero-window
connections, TIME-WAIT exhaustion, multicast subscription churn, and timers
all expiring together.

## Observability

A Toit-native stack can expose much better explanations than an opaque C
library. Every layer should have allocation-free counters when tracing is off:

- frames/bytes accepted, transmitted, and dropped by reason;
- checksum, length, route, and endpoint failures;
- socket queue bytes and high-water marks;
- TCP state transitions, RTT/RTO/cwnd/window, retransmissions, duplicate ACKs,
  out-of-order bytes, and zero-window time;
- active neighbors, fragments, sockets, and timers;
- memory reservations, refusals, driver leases, forced copies, and GCs;
- TLS full/resumed/fallback outcomes, negotiated profile, record sizes,
  handshake-arena high-water mark, credential bytes, and ticket-cache events,
  without logging identities, secrets, plaintext, or raw tickets;
- reactor batch sizes, yields, queue latency, and timer lateness.

Structured trace events should use stable connection and packet IDs and an
injected observer. Tests can assert trace sequences. Production can sample or
disable them. A bounded ring can retain the last state transitions without
allocating per event, which is particularly valuable after a field failure.

## Test architecture

### Test levels

1. **Pure data structures.** Deadline heap, serial arithmetic, interval sets,
   ring/chunk queues, checksum over chains, route lookup, and memory governor.
   Use model-based randomized tests and invariant checks.
2. **Codec and parser tests.** Golden valid packets, every truncation point,
   invalid lengths/checksums/options, builder/parser round trips, and mutation
   fuzzing. No real clock or interface.
3. **Protocol state machines.** Script socket actions, input packets, and
   manual time; assert output packets, socket readiness, memory accounting,
   state, and next deadline after every event.
4. **Virtual-link systems.** Two endpoints with deterministic fault injection;
   run long transfers, simultaneous open/close, loss, reorder, duplication,
   MTU changes, and low-memory policies.
5. **Compatibility.** Run the repository's existing socket, UDP, multicast,
   DNS, CoAP, TLS, close, timeout, task, and service-network tests unchanged
   against native sockets, lwIP, and the Toit provider where applicable.
6. **External conformance/interoperability.** packetdrill and scripted peers,
   Linux/BSD/lwIP interop, IPv6 conformance tooling, real TAP, and ESP32
   hardware-in-the-loop.
7. **Performance and endurance.** throughput, latency, copies, allocations,
   heap fragmentation, GC pause/frequency, buffer adaptation, connection churn,
   days-long timer/sequence wrap tests, and Wi-Fi reconnect loops.

The target is for every randomized deterministic test to report its seed and
emit a replayable event trace, with PCAP output where wire events are present.
The external peer now records bounded PCAP traces, and the TAP harness
preserves its logs/capture on failure. General deterministic failure traces,
PCAP export, and replay remain acceptance requirements.

### Existing tests in this repository

The current tests are valuable API contracts. In particular:

- [`socket-test.toit`](../tests/socket-test.toit),
  [`socket-task-test.toit`](../tests/socket-task-test.toit), and
  [`socket-timeout-test.toit`](../tests/socket-timeout-test.toit) cover stream
  behavior, blocking, concurrency, and timeouts;
- [`tcp-close-test.toit`](../tests/tcp-close-test.toit) and
  [`socket-close-test.toit`](../tests/socket-close-test.toit) cover close races
  and half-close behavior;
- [`udp-test.toit`](../tests/udp-test.toit),
  [`udp_multicast_test.toit`](../tests/udp_multicast_test.toit), and
  [`udp-reuse-port-test.toit`](../tests/udp-reuse-port-test.toit) exercise
  datagrams and current multicast semantics;
- [`services-network-test.toit`](../tests/services-network-test.toit) already
  exercises direct and proxied networking;
- DNS, CoAP, and TLS tests exercise real consumer logic, but inspect each
  fixture's transport: the existing CoAP client suites use mock transports or
  sockets and do not establish network-provider compatibility. The added
  `tcpip-coap-network-test.toit` runs the real CoAP client over direct/proxied
  TCP sockets with both receive backends, small reads, large payloads and
  disconnects. Scope and evidence are in
  [`tcpip-consumer-ledger.md`](tcpip-consumer-ledger.md).

The TLS suite is also an architectural asset. In particular,
[`tls-resume-session-test.toit`](../tests/tls-resume-session-test.toit),
[`tls-no-net-test.toit`](../tests/tls-no-net-test.toit), and
[`tls-server-cert-test.toit`](../tests/tls-server-cert-test.toit) cover the
existing hybrid handshake/record boundary, in-memory transport, resumption,
certificate roles, and public session API. Preserve these as TLS 1.2
compatibility tests; add TLS 1.3 tests rather than silently changing their
protocol assumptions.

They do not deeply test TCP's wire state machine, loss recovery, congestion
control, malformed input, or memory pressure. Passing them is necessary, not
sufficient.

### External implementations and tests to use

Use external projects in three different ways: architectural inspiration,
behavioral oracle, and source of test cases. Do not import code or tests without
checking the applicable license and preserving attribution.

- **smoltcp** is the closest architectural reference: a small event-driven
  embedded stack with explicit interface/socket/wire layers, packet views,
  loopback/TAP examples, fault injection, tests, fuzzing, and a 0BSD license.
  Its clarity is worth emulating. Its fixed/caller-provided buffering is not;
  it also documents missing TCP features such as SACK, timestamps, and sender
  silly-window avoidance.
- **Fuchsia Netstack3** is the best reference for separating a
  platform-agnostic core from bindings and for making fake contexts/clocks part
  of the architecture. Most of its core is host-testable independently of
  Fuchsia. Its scale and generic abstractions are more than this project needs.
- **gVisor Netstack** is a mature dynamic userspace stack and an excellent
  oracle for TCP edge cases, endpoint readiness, queue moderation, and explicit
  ownership transfer on writes. Its goroutine-heavy architecture and Linux
  socket breadth should not be copied into an embedded cooperative runtime.
- **FreeRTOS+TCP** is useful for embedded memory limits and hostile-input test
  ideas. Its repository includes unit tests and CBMC proofs for parser memory
  safety/data-structure invariants. The proofs cannot be transferred to Toit,
  but the preconditions and adversarial cases can.
- **Zephyr's native stack** is useful for link/stack separation, packet
  metadata, ownership rules, queue priorities, and statistics. Its documented
  TX path copies application data into internal buffers, which is precisely a
  cost this design should measure and avoid where ownership can move.
- **RIOT GNRC** demonstrates modular protocol composition over message-passing
  interfaces. It is useful for naming seams, but a task/message per layer would
  create avoidable allocations and scheduling overhead in Toit.
- **lwIP** remains a behavioral oracle and its unit packet tests contain many
  compact TCP edge cases. Tests should be translated into our event harness,
  not coupled to pbufs or PCB internals.

Useful external test assets:

- Google's **packetdrill** precisely scripts socket calls, packets, and timing
  for TCP/UDP/IPv4/IPv6 and can operate through TUN or real hardware. Build a
  Toit-stack adapter or run it as an external peer. The tool and scripts are
  GPLv2, so copying scripts into this repository needs an explicit licensing
  decision.
- **Linux networking selftests** provide socket/API stress and regression
  scenarios. Treat Linux as a peer/oracle rather than porting kernel-specific
  assumptions wholesale.
- **IPv6 Ready/TAHI** and the ETSI IPv6 suites are candidates when IPv6 claims
  are made. They require more harness infrastructure and are not substitutes
  for fast deterministic core tests.
- **RFC 9293 Appendix B** is a ready-made requirements index for TCP. Each
  applicable MUST/SHOULD should map to code, a test, or a documented unsupported
  decision. RFC 6298 test tables should directly drive RTO tests.

### Differential testing

Given an abstract trace of socket operations, packet faults, and time advances,
run the same scenario against the new stack and one or more of lwIP, Linux,
smoltcp, or gVisor. Compare externally visible packets and socket results while
allowing legitimate differences such as ephemeral values, ACK coalescing, or
congestion-control timing.

Differential results are evidence, not specifications. When stacks disagree,
the controlling RFC and interoperability behavior decide. This is especially
important because mature stacks also contain bugs and deliberate deviations.

## Toit-specific advantages to design toward

The project is worthwhile only if it exploits Toit rather than writing C in
Toit syntax.

- **One memory graph.** TCBs, queues, timers, routes, and most packet views are
  visible to one process heap. Closed or unreachable state is collectible and
  compactable.
- **Runtime-sized queues.** Buffer targets can adapt to memory, RTT, bandwidth,
  and application consumption instead of being fixed globally in sdkconfig.
- **Ownership transfer.** External byte arrays can move across process RPC
  without a data copy when the API permits consuming the sender.
- **Cheap isolation.** The network provider is isolated from applications;
  resources close automatically when a client/container dies.
- **Natural blocking facade.** Cooperative tasks and monitors can present the
  existing blocking reader/writer API over nonblocking core state.
- **Deterministic composition.** The same Toit objects can run with a virtual
  clock/link on host and with a native driver on ESP32.
- **Inspection and policy.** Buffer budgets, per-client quotas, TCP state, timer
  state, and drop reasons can be queried and changed through typed APIs.
- **Safer packet handling.** Checked byte-array access and semantic parsers
  avoid packed-struct casts and many spatial memory errors.
- **Easier specialization.** Product-specific routing, tracing, or constrained
  profiles can be ordinary Toit policy objects instead of forks of lwIP
  configuration headers.

These advantages are not automatic. Excess short-lived object allocation,
cross-process RPC copying, or retaining driver buffers until GC would erase
them. Allocation, copies, and lease lifetimes must be visible benchmark
dimensions from the beginning.

## Difficulties to resolve early

### 1. Driver and VM buffer ownership

Prove RX lease lifetime, release context, bounded callback queues, TX completion,
disconnect teardown, and compaction safety on every supported ESP32 family.
This is the primary feasibility gate.

### 2. Cross-process data semantics

Measure the current service RPC encoder for internal arrays, slices, and
external arrays. Define which APIs copy, borrow, or consume. Verify that TLS
and ordinary socket writers do not accidentally lose or duplicate buffers.

### 3. Scheduling under load

Toit tasks within a process are cooperative. Packet parsing and timer batches
must be bounded and yield. The provider process can run at high priority, but
it must not starve drivers, the system process, or application progress. Test
receive floods, ACK storms, and slow consumers on single- and multi-core chips.

### 4. Allocation failure atomicity

A managed heap makes reclamation possible but also puts allocation at many
implicit object-creation sites. Critical transition code should reserve
budgets, reuse small objects where profiling supports it, and remain correct if
an allocation fails. Fault-inject every allocation site in state-machine tests.

### 5. TCP specification breadth

The base TCP RFC delegates mandatory behavior to congestion-control and RTO
RFCs, and deployed peers exercise decades of edge cases. Maintain an explicit
requirements matrix. Avoid declaring success based on echo, HTTP, or happy-path
TLS alone.

### 6. GC latency and external memory

GC can reclaim and compact core state, but driver leases and external packet
buffers remain outside movable space. Account them, cap them, and measure
collections during traffic. A network process whose live receive queues are
larger than its heap will still have poor GC behavior even though the code is
written in Toit.

### 7. Protocol-driven denial of service

Fragmentation, listener backlogs, TIME-WAIT, neighbor queues, and out-of-order
TCP all turn tiny peer packets into retained local state. Per-source,
per-client, per-socket, and global budgets are part of protocol correctness on
an embedded device.

### 8. ESP-IDF lifecycle coupling

Today DHCP assignment, Wi-Fi events, hostname configuration, AP operation, and
DNS setup assume ESP-NETIF/lwIP behavior in several places. Replacing packet
processing also means auditing those lifecycle and configuration paths. The
stack must not leave an accidental second lwIP instance active.

### 9. TLS memory savings without a new security liability

The current build has large overlapping TCP, RPC, TLS-record, certificate, and
handshake allocations, but it also has a custom TLS 1.2 resume path and an old
Mbed TLS dependency. Establish per-allocation lifetime traces before choosing
a new backend. The hard part is not record syntax; it is producing exactly one
accepted state-machine path and one PKIX result for every hostile byte string,
with bounded work and no authentication downgrade. Strict DER, hostname and
path validation, transcript coverage, HelloRetryRequest, ticket fallback,
algorithm agility, native primitive contracts, protected ticket storage, and
all error/GC/allocation exits need adversarial tests and independent review.
This is a feasibility gate equal in importance to RX buffer ownership.

## Acceptance gates

These are properties of a releasable architecture, not implementation phases.

### Functional gate

- Existing network API tests pass unchanged through the new provider.
- The same stack core runs on Linux through unprivileged `VirtualLink` and
  configured `TapLink` backends without ESP-specific conditional behavior.
- Station DHCP, AP DHCP server, Ethernet, DNS, multicast, TCP half-close,
  reconnect, TLS, and CoAP work on target hardware.
- The documented IPv4 requirement matrix has no unexplained gaps.

### Correctness gate

- Applicable RFC 9293 MUST requirements and referenced RTO/congestion-control
  requirements map to deterministic tests.
- Packetdrill core scenarios and interoperability with at least Linux and lwIP
  pass under loss, reordering, duplication, and zero windows.
- Linux-kernel, lwIP, and Toit-stack differential runs use the same socket/event
  traces and preserve PCAP plus the deterministic seed on disagreement.
- Parser fuzzing and allocation-failure injection run continuously with no
  crash, leak, stuck timer, or invariant failure.
- TLS 1.3 full and ticket-resumed handshakes pass RFC 8448 traces,
  byte-boundary fragmentation tests, hostile-peer fuzzing, current interop,
  and safe ticket-rejection fallback.

### Security gate

- Production uses a supported TLS/crypto dependency with a documented update
  owner, security-advisory monitoring, and software bill of materials.
- TLS 1.3 uses authenticated 1-RTT resumption by default; 0-RTT is disabled
  unless an application-specific replay analysis and API explicitly enable it.
- External PSKs, where enabled, are unique, high entropy, identity-bound,
  version/KDF-separated, securely provisioned, and stored as opaque secrets.
- Serialized sessions and tickets are confidential, integrity protected,
  bounded, versioned, expiring, and safely disposable.
- New handshake, record, certificate-validation, or secret-storage code has
  completed independent security review before production enablement.
- Toit-based TLS and X.509 parsers use explicit byte/depth/count/allocation
  limits, strict DER, RFC 5280 path policy, and RFC 9525 DNS identity checking;
  they pass the maintained native backend's differential corpus, X.509 Limbo,
  NIST PKITS, and the project fuzzing gates.
- No authenticated state or plaintext is released until the relevant
  CertificateVerify, Finished, or record authentication check has succeeded.

### Memory/GC gate

- Every retained byte is attributed to driver, stack object, socket/client, or
  protocol cache.
- Hard budgets hold under adversarial traffic and slow consumers.
- Full compacting GC is exercised during active TCP/UDP traffic with no native
  pointer into moved heap storage.
- Closing a client or interface returns timers, leases, buffers, and TCBs to
  baseline without relying on a device restart.
- Completing, rejecting, timing out, or canceling a TLS handshake releases its
  arena, certificate chain, record buffers, TCP reservations, and secret
  handles to the defined steady-state baseline.

### Performance gate

- Benchmark reports count copies, allocations, external bytes, packets, RPCs,
  CPU time, throughput, latency, and GC pauses—not throughput alone.
- The compatibility send path has at most one stack-owned payload copy above
  the hardware driver; the owned path demonstrates transfer without that copy.
- RX bounds driver-buffer retention and proves sustained progress without
  starving the driver pool.
- Common HTTP/TLS/CoAP workloads are competitive with the lwIP baseline within
  agreed flash, RAM, CPU, and energy budgets.
- Reports separate full TLS handshake, ticket resumption, steady-state record,
  and application/TCP memory, and demonstrate that negotiated small records do
  not create pathological packet, CPU, or energy overhead.

### Operational gate

- PCAP and bounded structured trace can reproduce failures in the virtual
  harness.
- Drop reasons, timer lateness, queue high-watermarks, and per-socket TCP state
  are observable.
- Linux integration setup confines `CAP_NET_ADMIN` to a helper or pre-created
  TAP device; the VM/test process runs unprivileged in an isolated topology.
- lwIP can remain a build/runtime fallback until the gate is met, with the
  choice isolated below the stable `net` API.

## Decisions that need explicit agreement

1. Is the stack centralized in each network provider, accepting RPC overhead,
   or is a new shared-buffer capability added to make that boundary cheaper?
   This document recommends centralization plus owned-buffer transfer.
2. Is the supported ESP-NETIF custom-stack route sufficient, or will Toit
   accept dependence on Espressif private Wi-Fi APIs? This needs a prototype
   and an upgrade-cost decision.
3. Is IPv4 parity the replacement criterion, with IPv6 architecture present,
   or must IPv6 host conformance be part of removing lwIP?
4. May the public network API gain an explicit consuming write/receive-buffer
   API, or must zero-copy remain internal?
5. Which TCP extensions are product requirements beyond the mandatory base?
   SACK and timestamps are the most likely early candidates.
6. What per-interface, per-client, and per-socket memory defaults are safe on
   each supported device class?
7. Which external test assets may be copied/adapted versus executed as
   separately licensed tools?
8. Is a Toit TLS 1.3 handshake/record parser and PKIX validator an explicit
   adjacent product goal with audit and maintenance funding? This document
   recommends yes: keep only constant-time cryptographic mechanisms native, and
   retain a maintained complete backend as differential oracle and fallback
   until the Toit path independently meets the production gates.
9. Which deployments can provision unique external PSKs or raw public keys,
   and which require public-Web X.509 interoperability?
10. Does TLS remain in each socket-owning application process, or is an
    isolated secure-transport service justified for server workloads? It
    should not execute inside the TCP reactor in either case.

## Recommended source material

Primary sources and implementation references used for this design:

- [RFC 9293: Transmission Control Protocol](https://www.rfc-editor.org/rfc/rfc9293.html)
- [RFC 6298: Computing TCP's Retransmission Timer](https://www.rfc-editor.org/rfc/rfc6298.html)
- [RFC 5681: TCP Congestion Control](https://www.rfc-editor.org/rfc/rfc5681.html)
- [smoltcp repository and feature matrix](https://github.com/smoltcp-rs/smoltcp)
- [smoltcp layered API documentation](https://docs.rs/smoltcp/latest/smoltcp/)
- [Fuchsia Netstack3 contributor/core overview](https://fuchsia.dev/fuchsia-src/contribute/contributing-to-netstack/netstack3)
- [gVisor Netstack architecture](https://gvisor.dev/docs/architecture_guide/networking/)
- [gVisor endpoint ownership contract](https://github.com/google/gvisor/blob/master/pkg/tcpip/tcpip.go)
- [FreeRTOS+TCP repository, unit tests, and CBMC proofs](https://github.com/FreeRTOS/FreeRTOS-Plus-TCP)
- [Zephyr native network-stack architecture](https://docs.zephyrproject.org/latest/connectivity/networking/net-stack-architecture.html)
- [RIOT GNRC architecture](https://api.riot-os.org/group__net__gnrc.html)
- [lwIP TCP unit tests](https://github.com/lwip-tcpip/lwip/tree/master/test/unit/tcp)
- [Google packetdrill](https://github.com/google/packetdrill)
- [Linux networking selftests](https://github.com/torvalds/linux/tree/master/tools/testing/selftests/net)
- [IPv6 Ready test resources](https://www.ipv6ready.org/resources.html)
- [ESP-NETIF custom driver/custom TCP-IP stack manual](https://docs.espressif.com/projects/esp-idf/en/latest/esp32/api-reference/network/esp_netif_driver.html)
- [ESP-IDF Wi-Fi network glue](https://github.com/espressif/esp-idf/blob/master/components/esp_wifi/src/wifi_netif.c)
- [Linux kernel TUN/TAP documentation](https://docs.kernel.org/next/networking/tuntap.html)
- [Linux network namespace manual](https://man7.org/linux/man-pages/man7/network_namespaces.7.html)
- [Linux virtual Ethernet pair manual](https://man7.org/linux/man-pages/man4/veth.4.html)
- [RFC 8446: TLS 1.3](https://www.rfc-editor.org/rfc/rfc8446.html)
- [RFC 8448: TLS 1.3 example handshake traces](https://www.rfc-editor.org/rfc/rfc8448.html)
- [RFC 8449: TLS record-size-limit extension](https://www.rfc-editor.org/rfc/rfc8449.html)
- [RFC 5280: Internet X.509 PKI certificate and CRL profile](https://www.rfc-editor.org/rfc/rfc5280.html)
- [RFC 9525: service identity in TLS](https://www.rfc-editor.org/rfc/rfc9525.html)
- [RFC 9325: current TLS/DTLS deployment recommendations](https://www.rfc-editor.org/rfc/rfc9325.html)
- [RFC 9257: external PSK usage guidance](https://www.rfc-editor.org/rfc/rfc9257.html)
- [RFC 9258: external PSK importers](https://www.rfc-editor.org/rfc/rfc9258.html)
- [RFC 7250: raw public keys in TLS/DTLS](https://www.rfc-editor.org/rfc/rfc7250.html)
- [RFC 8879: TLS certificate compression](https://www.rfc-editor.org/rfc/rfc8879.html)
- [RFC 9001: TLS integration with QUIC](https://www.rfc-editor.org/rfc/rfc9001.html)
- [Mbed TLS footprint-reduction guidance](https://mbed-tls.readthedocs.io/en/latest/kb/how-to/reduce-polarssl-memory-and-storage-footprint/)
- [ESP-IDF Mbed TLS memory and configuration guidance](https://docs.espressif.com/projects/esp-idf/en/latest/esp32/api-reference/protocols/mbedtls.html)
- [Mbed TLS TLS 1.3 architecture and feature status](https://github.com/Mbed-TLS/mbedtls/blob/development/docs/architecture/tls13-support.md)
- [Mbed TLS ECDHE-PSK buffer-overflow advisory, CVE-2026-50580](https://mbed-tls.readthedocs.io/en/latest/security-advisories/mbedtls-security-advisory-2026-07-tls12-ecdhe-psk-client-buffer-overflow/)
- [Mbed TLS serialized-state advisory, CVE-2026-34877](https://mbed-tls.readthedocs.io/en/latest/security-advisories/mbedtls-security-advisory-2026-03-serialized-data/)
- [BearSSL I/O-buffer architecture](https://bearssl.org/api1.html)
- [picotls TLS 1.3 implementation](https://github.com/h2o/picotls)
- [wolfSSL static-buffer allocation](https://www.wolfssl.com/docs/static-buffer-allocation/)
- [tlsfuzzer protocol test suite](https://github.com/tlsfuzzer/tlsfuzzer)
- [Project Wycheproof test vectors](https://github.com/C2SP/wycheproof)
- [C2SP X.509 Limbo test suite](https://github.com/C2SP/x509-limbo)
- [NIST PKI testing resources and PKITS](https://csrc.nist.gov/projects/pki-testing)
- [Cloudflare TLS 1.3 configuration](https://developers.cloudflare.com/ssl/edge-certificates/additional-options/tls-13/)
- [Cloudflare-supported cipher suites](https://developers.cloudflare.com/ssl/edge-certificates/additional-options/cipher-suites/supported-cipher-suites/)
- [Cloudflare certificate FAQ](https://developers.cloudflare.com/ssl/faq/)
- [Cloudflare post-quantum TLS product support](https://developers.cloudflare.com/ssl/post-quantum-cryptography/pqc-cloudflare-products/)

## Bottom line

The most promising design is not “TCP in a library called by every program”.
It is a managed, inspectable network subsystem written mostly in Toit, owning
one interface and serving isolated application processes. Its protocol core is
deterministic and allocation-aware; its native surface is a link-buffer lease;
its timer queue is explicit and testable; and its public behavior stays behind
the existing `net` API.

If the ESP-IDF buffer lease and cross-process ownership experiments succeed,
the rest is a large but tractable protocol-engineering project with unusually
good testability. If they fail, writing TCP first would only produce a clean
state machine behind the same bad copy and memory boundary. That is why those
two boundaries, followed by the deadline engine and TCP receive/send queue
invariants, are the parts to settle before treating this as a replacement
rather than a research stack.

TLS should follow the same principle. Moving hostile-input parsing, protocol
state, PKIX policy, byte ownership, and temporary lifetimes into Toit is a
worthwhile security and memory-management goal; constant-time cryptographic
mechanisms stay behind a narrow native interface. A bounded full TLS 1.3
handshake is the mandatory first-contact and fallback path, including for
Cloudflare-backed HTTPS. TLS 1.3 ticket resumption with PSK-DHE is the normal
cheap reconnect, and unique external PSKs remain a controlled-deployment
option. None of these paths ships without differential validation, hostile
corpora, independent review, and an operational update owner.
