# Toit TCP/IP stack: status

The rebased dual-stack implementation runs in opt-in ESP32 firmware built with
`make esp32-tcpip`. It provides the normal Toit Wi-Fi, network, TCP and UDP
services. Wi-Fi configuration, reconnection policy and network protocols
run in Toit. The ESP-IDF driver handles the radio, 802.11 MAC and link
authentication and hands Ethernet frames to Toit.

Updated 2026-12-16.

The stack lives in `lib/net/tcpip`. The design is described in
[`toit-tcpip-stack-design.md`](toit-tcpip-stack-design.md).

## What exists

| Module | Content |
| --- | --- |
| `stack.toit` | Synchronous protocol core: Ethernet, ARP, IPv4 (loopback, routing, fragmentation, reassembly), ICMP, UDP, TCP glue, DHCP glue, IGMP glue. |
| `ipv6-host.toit`, `ipv6-reassembly.toit` | IPv6 loopback, link-local addressing, Neighbor Discovery, duplicate address detection, router discovery, SLAAC, recursive DNS servers, ICMPv6, MLDv1, fragmentation and bounded reassembly. |
| `tcp.toit`, `tcp-listener.toit` | TCP with pooled chunk queues for send/receive, header prediction fast path, per-connection header templates, RFC 5961 checks with challenge-ACK throttling, NewReno with limited transmit, receiver SACK, delayed ACK, Nagle, SWS avoidance, persist, keepalive, downward path MTU discovery, compact TIME-WAIT entries with reuse, bounded half-open table and SYN cookies on overflow. |
| `dhcp4.toit`, `dhcp4-server.toit` | DHCP client (first offer, one ARP probe, hostname, renew/rebind) and a small SoftAP server. |
| `igmp.toit`, `udp.toit` | IGMPv2 host with v1 compatibility; UDP endpoints with broadcast, multicast, shared bindings. |
| `neighbors.toit`, `deadline-queue.toit`, `effects.toit` | ARP cache with per-entry queue and LRU eviction, indexed min-heap timers, typed effects. |
| `network.toit` | `StackNetwork`: a `net.Interface` running the core on one reactor task with ordinary blocking sockets. |
| `raw-wifi.toit`, `tap.toit`, `virtual_link.toit` | Links: ESP32 raw Wi-Fi (`src/resources/raw_wifi_esp32.cc`), Linux TAP, in-memory virtual link. |
| `system/extensions/esp32/wifi_tcpip.toit` | The Wi-Fi network provider used when firmware is built with `make esp32-tcpip`. |
| `raw-ethernet.toit`, `lib/esp32/net/ethernet-tcpip.toit` | Raw ESP-IDF OpenETH link and Ethernet service for the emulated ESP32. |

The host suite covers loss and retransmission, DHCP, multicast, loopback,
socket services and DNS and TLS consumers over both direct and proxied
sockets. All 17 deterministic TCP scenarios pass, including the reset-limit
scenario. The independent Linux TAP peer also passes all 16 scenarios in
the shared RFC 9293 corpus at both optimization levels. See the
[conformance runner instructions](../tests/conformance/README.md).

The TCP listener keeps existing half-open handshakes when its table fills.
It can use a stateless SYN cookie for a new handshake while the accept
queue has space. The cookie path negotiates a conservative MSS and omits
SACK. The normal connection path uses RFC 6528 initial sequence numbers.
Only the conformance runners supply scripted sequence numbers.

TCP treats matching ICMP errors as advisories. A fragmentation-needed
message must quote the admitted segment's sequence, IPv4 identification,
length and DF flag before it can lower the path MTU. A retransmission
timeout confirms the reduction. Acknowledging the original transmission
cancels it. Upward probing remains open.

The public `tcp.Socket.keep-alive` property works on direct, proxied and
TLS sockets. External classes that implement `tcp.Socket` must provide its
getter and setter. Proxied keepalive requires a provider with the new
socket option.

## Connectivity and closure

The Toit stack keeps the network handle open while Wi-Fi reassociates or
DHCP reacquires a lease. An open handle alone says nothing about whether
the link is up. Use `on-connectivity-changed` to observe local connectivity
and `on-closed` for terminal closure. Older providers such as the lwIP
Wi-Fi service still close on disconnection.

```toit
import net

watch network/net.Client:
  network.on-closed:: print "Network closed"
  if network.supports-connectivity-events:
    network.on-connectivity-changed:: | state/net.Connectivity |
      if not state.link-up: print "Link down"
      else if not state.address: print "Waiting for an address"
      else: print "Local address $(state.address)"
```

Each handle can have one listener. Registration delivers an asynchronous
initial snapshot. Subsequent snapshots report changes to the link or the
preferred local address (IPv4, falling back to IPv6). Renewing the same
address is silent. While a listener is busy, only the latest pending state
is retained. Pass null to unregister. Closing a handle cancels pending
delivery. An already running callback can finish.

`state.is-connected` means the link is up and an address is configured.
This includes IPv6 link-local addresses. It does not guarantee Internet
access or survival of an existing socket. A static IP can remain configured
with the link down.

The same API is available directly on `StackNetwork`. For a generic
`net.Interface`, check for `net.ConnectivityInterface` before testing
`supports-connectivity-events`. Network clients use a capability bit in
the connect reply so older providers receive no subscription requests.

## Ethernet in QEMU

The [OpenETH test](../tests/qemu/README.md#run-ethernet-with-the-toit-tcpip-stack)
builds the ESP32 with lwIP disabled. ESP-IDF handles the emulated MAC and
PHY. The native adapter queues up to eight driver-owned allocations and
lends one frame at a time to the Toit reactor. The reactor releases each
frame after parsing. The driver copies outgoing frames into its transmit
descriptors before returning.

`EthernetServiceProvider.mac-openeth` from `esp32.net.ethernet-tcpip`
provides both `net.ethernet.open` and `net.open`. The clients share one
interface and the last close stops the driver. DHCP, TCP and UDP run in
Toit. This tests the Ethernet path independently of Wi-Fi. Physical
RMII and SPI devices still need driver integration and board testing.

## IPv6

IPv4 remains enabled by default. In firmware built with `make esp32-tcpip`,
pass `--ipv6` to `wifi.open`, `wifi.configure` or `wifi.establish` with
the SSID and password, or set `wifi.CONFIG-IPV6` to true in the configuration
map. Enable it when opening the first client of a shared Wi-Fi connection.
The provider runs IPv6 autoconfiguration alongside DHCPv4. An IPv6 station
can keep a usable IPv6 address if DHCPv4 times out. The SoftAP provides
link-local IPv6 connectivity and a DHCPv4 server. It does not advertise an
IPv6 prefix or forward traffic.

A direct `StackNetwork` accepts `network.enable-ipv6` or
`network.enable-ipv6 --address=(net.IpAddress.parse "fd00::2")` for a
static /64. Use `network.ipv6-addresses` to see addresses that have passed
duplicate address detection. The ordinary `address` property prefers IPv4.
The same TCP listener and UDP socket can serve both families. Link-local
addresses belong to the network instance, so literals omit zone suffixes.

The IPv6 host uses MAC-derived interface identifiers and /64 prefixes.
It supports SLAAC and recursive DNS server options in router advertisements.
Limits include four simultaneous reassemblies, 16 KiB of retained fragment
data per interface and 8 KiB per source. DHCPv6, privacy addresses, IPsec,
active routing headers and jumbograms are outside this implementation.
The Linux TAP tests exercise TCP, UDP, ping and bidirectional fragmentation.
The host tests also cover IPv6 DNS, multicast, loopback, address lifetimes
and TCP recovery after an ICMPv6 Packet Too Big message.

## Design rules

- The core doesn't handle failed allocations. A provider that runs out of
  memory fails like any other process; the system restarts it. Every
  transition is "allocate, then mutate, then emit effects". The core
  therefore asks a guard (`memory-guard.toit`) before it opens another
  connection, see "Many connections" below.
- The raw Wi-Fi link lends one receive buffer at a time to the reactor.
  Parsing and checksums read that buffer directly. The reactor releases it
  after each frame, and the stack copies only the bytes it retains. Link
  transitions drop queued frames and keep the active borrow valid until
  frame handling finishes. Direct sockets can hand a whole receive chunk to
  the application. Wi-Fi sockets served through RPC use `TcpPolicy` with
  `--transfer-reads`. Reads above 128 bytes fill an external reply buffer
  directly so the message encoder can transfer a standalone allocation
  without another payload copy. The receive queue reuses its own chunks.
  Each UDP recipient owns its payload and address bytes.
- The stack builds outgoing frames in reusable storage. ESP-IDF takes one
  copy when handing the frame to the Wi-Fi driver. Proxied sends copy the
  application data into the service message so TCP writes and UDP sends
  leave the caller's buffers reusable. When a full queue wakes a writer,
  TCP checks again whether it can keep the whole RPC argument. If only a
  prefix fits, it copies that prefix and reports the partial write.
  UDP sends that fit the link MTU
  write the payload and checksum directly into the transmit frame.
- Timers are absolute microsecond deadlines in one heap; the reactor sleeps
  until the earliest one or until the link or a socket call wakes it.

## Building and flashing

`make esp32-tcpip` (or `make esp32-tcpip ESP32_CHIP=esp32s2`) builds
`build/<chip>-tcpip/firmware.envelope` with lwIP disabled and the Toit-stack
provider installed as the system Wi-Fi service. The default `make esp32`
firmware is unchanged. Jaguar rejects any SDK version mismatch, so build the
host SDK and the firmware from the same commit, and compile Jaguar's own
snapshot against that SDK before `jag flash`:

```
toit compile -O2 --snapshot -o <jagdir>/assets/jaguar.snapshot <jaguar>/src/jaguar.toit
JAG_TOIT_REPO_PATH=$PWD <jagdir>/jag flash build/esp32-tcpip/firmware.envelope --chip esp32 --port ...
```

## Sharing the radio

The Toit firmware supports one station, one SoftAP and one ESP-NOW service
on the same radio. Open the two networks in either order. Keep the returned
clients and use the appropriate client for each socket.

```toit
import esp32.espnow
import net.wifi

with-interfaces upstream/string upstream-password/string
    local/string local-password/string [use]:
  station := wifi.open --ssid=upstream --password=upstream-password
  try:
    ap := wifi.establish --ssid=local --password=local-password
        --channel=station.access-point.channel
    try:
      service := espnow.Service --channel=0
      try:
        use.call station ap service
      finally:
        service.close
    finally:
      ap.close
  finally:
    station.close
```

Each network has its own protocol state, DHCP role, DNS configuration,
socket bindings and receive queue. The provider does no forwarding or NAT.
The station's associated channel takes precedence. ESP-NOW uses the station
MAC and follows Wi-Fi with `--channel=0`. An explicit ESP-NOW channel must
match the active radio at open time. The default is still 6. A later channel
change can interrupt communication with fixed-channel peers.

The [two-board test](../examples/tcpip/dual-wifi.md) passed on two classic
ESP32s. Each board joined the other's AP. Both APs used the same subnet,
IP address and ports. A scan while serving a station, rejection of a
conflicting ESP-NOW channel and ESP-NOW broadcast exchanges all passed.
With ESP-NOW still open, each station sent 256 KiB to the other board's AP,
one transfer at a time. Both receivers verified the checksum. The minimum
sampled free memory across both boards was 42.4 KiB, and the smallest
observed largest free block was 32 KiB. TCP and UDP continued to work on
the original link after each extra interface closed.

## Adapting to memory pressure (classic ESP32, 2026-12-16)

The Wi-Fi provider samples free memory and the largest free block every
125 ms while at least one network is open. Station and SoftAP share the
decision and the system process GC target. Each interface has its own
chunk cache and Wi-Fi receive queue.

| Budget | TCP bytes per direction per socket | Maximum socket read | Cached chunks | Wi-Fi RX frames | GC target |
| --- | ---: | ---: | ---: | ---: | ---: |
| Normal | 5840 | 5840 | 4 | 12 | 32 KiB |
| Constrained | 2920 | 2920 | 1 | 6 | 28 KiB |
| Critical | 1460 | 1460 | 0 | 3 | 24 KiB |

Free memory below 56 KiB or a largest block below 32 KiB triggers
constrained mode. Below 32 KiB free or a largest block below 16 KiB the
provider enters critical mode. Recovery uses the largest budget supported
by both of the last two samples. Leaving critical mode requires 44 KiB
free and a 24 KiB block. Returning to normal requires 68 KiB free and a
48 KiB block. Two qualifying samples can take the provider directly from
critical to normal. The GC targets leave the system heap ceiling intact.

Up to three TCP connections of an interface can use the bytes in the table.
More connections share the memory of three: with ten connections in the
normal mode, each one has 1752 bytes per direction. The minimum is 536
bytes. The limits grow again when connections close.

TCP throttles new writes and preserves unacknowledged bytes. It retires
previously advertised receive space as the application reads, keeping the
right edge of the receive window valid. The Wi-Fi limit applies to new
frame admissions. Existing frames drain normally. The driver can drop
arrivals when the queue is full. Tightening frees spare chunks and requests
collection. The system heap ceiling and Wi-Fi driver pools stay unchanged.

The ceiling leaves 64 KiB of the memory that is free at boot to the driver
and the applications, or half of it on small targets. It only has to hold
live data: the device restarts when the system process needs more. The GC
target keeps the garbage of the stack small.

In the [pressure benchmark](../examples/tcpip/pressure.md) the station
held 1 KiB external arrays while uploading to a second ESP32 running the
stock SoftAP. The same application snapshot ran once on the previous
fixed-budget firmware and once on the adaptive firmware. Each connection
carried 256 KiB in each direction and 50 single-byte echoes. All checks
passed. The table shows sampled minima in KiB and write rates in kbit/s.

| Application RAM held | Fixed free | Adaptive free | Fixed largest block | Adaptive largest block | Fixed rate | Adaptive rate |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 0 KiB | 58.6 | 55.2 | 52 | 44 | 510 | 414 |
| 24 KiB | 47.2 | 52.4 | 32 | 40 | 526 | 218 |
| 40 KiB | 25.5 | 32.5 | 8 | 16 | 374 | 238 |
| 48 KiB | 18.1 | 30.3 | 0.8 | 8 | 277 | 185 |
| Released | 68.6 | 67.5 | 48 | 52 | 463 | 402 |

The stages are short and the radio varies between runs. The numbers are
observations for this workload. They do not guarantee an allocation size.

An extended run held 0, 32, 48, 56, 64 and finally 0 KiB. Allocation size
mattered. With 4096-byte external arrays, the 64 KiB stage ran at 184 kbit/s
with 17.6 KiB free and a 12 KiB largest block. After release the rate reached
422 kbit/s. With 512-byte arrays the transfer still completed, but that
stage took 42.5 seconds at 8 kbit/s and the largest block fell to 1512 bytes.
An earlier instrumented build using 1024-byte arrays timed out at the
64 KiB stage with about 19 KiB free and less than 1 KiB contiguous. All
three runs completed the 56 KiB stage. These measurements predate the VM pool described below. The network
controller alone could not compact application buffers.

The simultaneous station, SoftAP and ESP-NOW test also passed with the
adaptive policy. Across both boards, the minimum sampled free memory was
48.9 KiB and the smallest observed largest free block was 40 KiB. Both
links transferred 256 KiB with checksum verification. The original link
continued to work after closing the additional interfaces.

### Many connections

A new connection is refused if the memory doesn't suffice for it: `connect`
throws `RESOURCE_EXHAUSTED`, and the SYN of a peer is dropped, so that the
peer tries again. A warning is logged once when a connection is refused or
dropped for low memory. Beyond the first three, a connection needs 4 KiB for
itself, 4 KiB for each open connection (less what it has already buffered),
and 12 KiB that stay free for garbage and the driver. The first three need 4,
8 and 12 KiB of free memory. Before a local `connect` is refused, garbage is
collected first; if memory is still short, connections are dropped that the
application has closed but that still wait on an unresponsive peer, and
garbage is collected again. Incoming peer SYNs only check the current free
memory without forcing garbage collection. The memory below the limit for the
heap of the system process counts with 8 KiB more, because that limit already
leaves memory for the driver and the applications.

A dropped connection whose data wasn't acknowledged is reset, so that the peer
notices it. Garbage is also collected before a retransmission if less than
8 KiB are free: the driver might have had no memory for the answer. Peers can
cause at most one of these collections per second.

Data of open connections is never dropped because of the memory. The limits of
the queues bound it. Dropping didn't lower the peak of the memory in QEMU, and
a connection whose data is always dropped can't continue.

## VM pool for external buffers (classic ESP32, 2026-12-16)

The [VM](../src/heap.cc) now packs repeated 512- and 1024-byte
`ByteArray.external` requests into per-process 4096-byte pages. A single
buffer stays on malloc. The VM starts a pool when it sees another owned
standalone buffer of that size. If a page would exceed the process budget
or cannot be allocated, the VM tries a standalone allocation. Native I/O
allocators and Wi-Fi driver loans keep their existing storage.

The process pays for a whole backing page until its last slot goes away.
A partially occupied page can therefore cost more than separate allocations.
A descriptor holds the weak references, data addresses and pin counts outside
the page. On a 32-bit target it takes 140 bytes before malloc overhead,
replacing four or eight separate finalizer nodes. Like other VM metadata,
this descriptor affects system free memory but is outside the process's
external payload accounting.

Every collection releases empty pages. Full collections and hard allocation
retries also compact partly occupied pages when a whole page can be returned
using existing holes. The collector skips pinned sources and never allocates
a scratch page. The native regression checks both sizes with four initially
full pages. Keeping every other buffer live reduces that to two pages,
preserving every byte.

### On-device verification

The [ordinary VM workload](../examples/tcpip/evacuation/README.md) used the
same pair of classic ESP32s as the original experiment. It held 0, 32, 48,
56 and 64 KiB, dropped alternate arrays, then released everything. Each
direction transferred 256 KiB with checksum checks, followed by 50 echoes.
The station checked both ends of each surviving array. It used the normal
VM with no heap probe or application-level packing.

| Array size | Earlier separate allocations at 64 KiB | VM pool at 64 KiB | Minimum free during that stage | Largest free block before upload at 64 → 32 KiB |
| --- | ---: | ---: | ---: | ---: |
| 512 B | 7 kbit/s | 184 kbit/s | 7744 B | 8 → 44 KiB |
| 1024 B | Timeout, then system OOM | 183 kbit/s | 10568 B | 8 → 44 KiB |

These are single runs of each size on the final firmware. The original runs
included the allocator probe before timed writes. Radio conditions and
unrelated allocations vary. The 512-byte run briefly had only 1536 bytes
contiguous during upload. Packing improves the chance of progress without
guaranteeing a particular allocation size or rate.

### Native ownership rules

Use the `borrowed_` prefix for raw pointers into VM byte storage, including
out parameters and pointers derived by slicing or casting. For example,

```cpp
const uint8* borrowed_payload = data.borrowed_address() + from;
memcpy(destination, borrowed_payload, length);
```

Use the bytes synchronously. A borrow expires at the first safepoint,
change of backing storage or return from the primitive. Never free, resize,
queue or retain the pointer. The same rule applies to `String::borrowed_cstr()`.
For longer lifetimes, copy the bytes or pin the backing array when supported.

Movability belongs to the backing allocation. [Slice resolution](../src/objects.cc)
adjusts the pointer before `Blob::borrowed_address()` is called. Mutable access can
also replace a copy-on-write backing. Pinning only in that accessor would
miss direct `ByteArray::Bytes` access and other paths.

* A pooled array carries a distinct tag and a slot handle. Borrowing its
  bytes through a view such as `Blob` does not keep the array alive. The
  scheduler suspends a process before collecting it from another thread.
* A native operation that retains pooled bytes must acquire a move-only
  [`ByteArray::Pin`](../src/objects.h) on the backing array before handing
  out `pin.pinned_address()`. Resolve slices to the backing array first. The slot is
  a strong GC root until the last pin is destroyed. Keep the pin through
  completion or confirmed cancellation. Pin bookkeeping runs on the VM
  thread, with workers accessing only the bytes. A surviving pin keeps
  its page alive through process teardown.
* [IPC](../src/messaging.cc) prepares an independent copy and releases the
  sender's slot only when committing the message. [TLS](../src/resources/tls.cc)
  copies the requested suffix before consuming the slot. Pinned sources
  retain their contents. Only standalone owned allocations can be detached
  or resized through the malloc API.

The C++ type system cannot stop a primitive from retaining a bare pointer
from a short-lived view. Review new asynchronous consumers for that contract.
The native test exercises independent pins, relocation, message rollback,
discard, heap limits and shutdown under AddressSanitizer.

## External buffers and fragmentation (classic ESP32, 2026-12-16)

The [evacuation experiment](../examples/tcpip/evacuation/README.md) suggests
starting with dedicated pages for common buffer sizes. Moving live buffers
becomes useful when lifetimes vary and pages are partly empty.

The same classic ESP32 pair ran a Toit station and a stock lwIP SoftAP.
The station held application buffers while uploading on an established
TCP connection. At 64 KiB of live application data, these were the first
runs for each layout. Each stage sent 36 KiB. Heap snapshots precede the
timed stage. Radio throughput varies between runs.

| Backing layout | Free bytes | Largest raw extent | Extra 4 KiB pages in replay | Upload kbit/s |
| --- | ---: | ---: | ---: | ---: |
| 128 × 512 B | 19616 | 8192 | 1 | 7 |
| 64 × 1024 B | 21496 | 3032 | 0 | Timeout |
| 16 × 4096 B | 23304 | 12288 | 0 | 197 |
| 64 × 1024 B slices on 16 pages | 21536 | 12288 | 0 | 319 |

The two 1 KiB layouts had almost identical free byte counts. With separate
allocations a 4096-byte arena has 4072 bytes after its prefix and sentinel.
Three 1032-byte chunks leave 976 bytes, too little for a fourth. Only two
spare slots existed across the heap. Even ideal rearrangement inside the
existing arenas could release zero pages. Three more arenas containing test
buffers also had VM finalizer nodes as their only other live allocations.
With slices, each backing allocation takes a full page directly. The second
packed run reached 275 kbit/s at 64 KiB. Both packed runs passed the transfer
checksums and 50 echoes. The 512-byte run took 39 seconds at that stage.
A repeat with separate 1 KiB arrays exhausted memory in the system process
during that stage. Its snapshot failed serial validation and was excluded
from the replay.

### After dropping alternate buffers

The replay keeps all other allocations fixed and pays for destination space.
These are independent maxima for page count and longest contiguous run.
The 1 KiB run dropped alternate buffers earlier to stay below the timeout.

| Layout | Live KiB before → after | Extra pages possible | Longest free run before → after replay |
| --- | ---: | ---: | ---: |
| 512 B | 64 → 32 | 10 | 8 → 20 KiB |
| 1024 B | 56 → 28 | 10 | 12 → 40 KiB |
| 4096 B | 64 → 32 | 0 | 16 → 52 KiB |

The packed Toit control actually moved data. After alternate slices died,
all sixteen pages were still live. The station copied 31 KiB within its
own pool and released eight backing pages. It verified the surviving
markers. Across two runs, the longest observed free run grew from 12 and
16 KiB respectively to 44 KiB after packing and GC. Other allocations could
change across the settling intervals. The experiment excludes packing time
from the upload rate and does not measure a general VM compactor.

## Wired Linux peer (classic ESP32, 2026-12-16)

### Baseline with 2048-byte write RPCs

The [LAN benchmark](../examples/tcpip/linux-peer.md) ran on one classic
ESP32 with the lwIP and Toit providers from this branch. Linux used Ethernet.
All four associations used channel 2 with RSSI from −42 to −39 dBm. The
first pair used the same access point, checked by BSSID. We reversed the
order for the second pair. Each pair used the same application snapshot
for both providers. The first pair used a prototype of the extended test
and the second used the published `EXTENDED` mode.

Each run timed five 256 KiB transfers and one 4 MiB transfer in each
direction, followed by three separate 256 KiB rounds for heap sampling.
All 36 connections passed length, Adler-32 and echo checks. The application
reused a 4096-byte external send buffer and enabled TCP_NODELAY. Small
transfer rates below are medians of five rounds. Large transfer rates are
single observations. All rates are decimal Mbit/s from the ESP32's perspective.

| Run | Station | 256 KiB down | 256 KiB up | 4 MiB down | 4 MiB up |
| ---: | --- | ---: | ---: | ---: | ---: |
| 1 | lwIP | 1.803 | 4.575 | 1.979 | 4.426 |
| 2 | Toit | 1.626 | 1.054 | 1.619 | 0.995 |
| 3 | Toit | 1.621 | 1.022 | 1.744 | 0.987 |
| 4 | lwIP | 1.834 | 4.387 | 1.762 | 4.124 |

Across ten small transfers per provider, Toit reached 89% of lwIP's
median download rate and 24% of its median upload rate. The median of
the per-round mean echo times was 17.7 ms for Toit and 6.1 ms for lwIP.
Near the end of the second pair's 4 MiB downloads, Linux `ss -tin` reported
receive-window limits for 100% of busy time with Toit and 99% with lwIP.
These counters describe the Linux sender during download.

Memory figures are in KiB. Each column gives the lower observation across
the two runs. Idle samples follow a collection with Wi-Fi connected and
the TCP socket closed. Transfer samples follow each read or write and can
miss short-lived allocations. Toit returned about 10 KiB more free heap
after the last collection but dipped about 16 KiB lower during download.

| Station | Idle before sampling | Download free / largest | Upload free / largest | Idle after sampling |
| --- | ---: | ---: | ---: | ---: |
| lwIP | 82.1 | 69.7 / 60 | 63.2 / 60 | 82.1 |
| Toit | 84.2 | 53.3 / 44 | 62.3 / 52 | 92.6 |

### Larger TCP write RPCs

The TCP proxy split every 4096-byte application write into at least two
requests. An experiment doubling the limit to 4096 bytes raised median
upload throughput to 1.485 Mbit/s. The final client checks available memory
before encoding writes over 2048 bytes. It retains the 2048-byte cap if
free memory falls below 56 KiB or the largest free block falls below
32 KiB. This check is independent of the
provider's periodic budget decisions. Recompile the application to use it.

Each follow-up ran the same extended benchmark once on the same board,
channel and Linux peer. The system firmware stayed fixed. The last two
columns show the lowest sampled free heap and largest block in KiB.

| TCP write cap | 256 KiB down | 256 KiB up | 4 MiB down | 4 MiB up | Download free / largest | Upload free / largest |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Fixed 4096 | 1.607 | 1.485 | 1.847 | 1.475 | 57.1 / 48 | 59.9 / 52 |
| Adaptive 2048 or 4096 | 1.710 | 1.443 | 1.646 | 1.464 | 53.2 / 44 | 54.1 / 48 |

Relative to the ten baseline Toit rounds, the adaptive client's median
upload improved 38%. Linux reported about 1347 bytes per incoming data
segment near the end of the sustained upload, up from 1024 in run 3.
The minimum sampled free heap during upload fell by 8.2 KiB. After the
last collection 92.6 KiB was free. These measurements cover a single
busy socket. Simultaneous uploads can put more pressure on memory.

For a separate [pressure test](../examples/tcpip/pressure.md) the station
used the Linux peer, a 4096-byte send buffer and 1024-byte external
allocations. With 0, 32, 48, 56, 64 and finally 0 KiB held, the application
wrote at 1520, 935, 669, 694, 686 and 1196 kbit/s. At 64 KiB held, minimum
sampled free memory was 12.6 KiB and the minimum largest block was 4 KiB.
After release these rose to 75.6 and 68 KiB. Each stage timed just 40 or
44 KiB of writes. The peer verified the entire 256 KiB upload and all
50 echoes completed on the original connection.

## Application-owned Wi-Fi and TCP/IP (classic ESP32, 2026-12-16)

The [bundled benchmark](../examples/tcpip/linux-peer.md#run-the-stack-inside-the-application)
opens the station and runs the reactor in the application process. It
calls the provider's setup code directly without registering a service.
The benchmark uses ordinary `net.Interface` sockets. This eliminates the
socket RPCs. TCP still copies ordinary writes into its retransmission
queue so that the application can reuse the send buffer immediately.

The experiment has two deployment options. The first leaves the system
Wi-Fi service installed and idle. The second uses
[`boot_bundled.toit`](../system/extensions/esp32/boot_bundled.toit) to
omit that service entirely. The application snapshot is identical in
both cases. The native driver still grants only one station interface.
This is a single-owner experiment. It does not reserve the interface for
a particular container ID or export networking to other applications.

| Deployment | Application snapshot (bytes) | Firmware binary (bytes) |
| --- | ---: | ---: |
| System provides Wi-Fi and TCP/IP | 132104 | 1589072 |
| Bundled, system service idle | 281112 | 1654608 |
| Bundled, system service omitted | 281112 | 1523536 |

These are optimized snapshot sizes and the output of
`firmware extract --format binary` with the benchmark installed.
Omitting the duplicate stack saved 128 KiB in the firmware binary.
The result was 64 KiB smaller than the service-based deployment.
The full flash images all occupy 4 MiB including padding.

The same Linux peer and classic ESP32 ran the extended test described
above. All rows use 4096-byte application writes with TCP_NODELAY.
Rates are Mbit/s.
The 256 KiB columns are medians of five connections. Each 4 MiB column
is a single transfer. RTT is the median of the five mean echo times.

| Station | Channel / RSSI (dBm) | 256 KiB down | 256 KiB up | 4 MiB down | 4 MiB up | RTT (ms) |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| Service, first run | 9 / −66 | 1.584 | 1.392 | 1.751 | 1.388 | 19.1 |
| Bundled, system service idle | 2 / −42 | 2.329 | 1.388 | 2.345 | 1.421 | 11.8 |
| Bundled, local reads | 2 / −42 | 2.239 | 1.453 | 2.274 | 1.385 | 11.6 |
| Bundled, system service omitted | 2 / −40 | 2.081 | 1.382 | 2.181 | 1.370 | 11.6 |
| Service, second run | 2 / −39 | 1.638 | 1.381 | 1.680 | 1.475 | 18.5 |

Minimum free system heap and largest block in KiB were sampled during
three additional transfers per run. Idle measurements follow collection
after the last socket closed, with Wi-Fi still connected.

| Station | Download free / largest | Upload free / largest | Idle free |
| --- | ---: | ---: | ---: |
| Service, first run | 50.9 / 44 | 53.8 / 48 | 84.2 |
| Bundled, system service idle | 67.6 / 64 | 71.5 / 68 | 88.4 |
| Bundled, local reads | 67.6 / 64 | 70.8 / 68 | 84.3 |
| Bundled, system service omitted | 67.8 / 64 | 73.7 / 68 | 86.8 |
| Service, second run | 57.3 / 40 | missing / 48 | 92.7 |

The second service run and the standalone build associated on the same
channel within 1 dB of one another. Bundling improved the median download
rate by 27% and the sustained download rate by 30%. Median uploads were
within 1 kbit/s of each other. The serial log lost digits from the second
service run's upload heap sample. The peer verified the data.

The local reads trial disabled `TcpPolicy.transfer-reads` in the
application to allow direct delivery of a complete receive chunk.
The other runs kept the provider's normal transferable buffers.

### Upload packet sizes

With TCP_NODELAY, the Linux peer received about 963 bytes per data
segment from the standalone application and 1359 from the second
service run. These estimates use `ss -tin` counters near the end of the
4 MiB upload. The faster local writer can reach the limit of the send
queue partway through an application write. TCP_NODELAY allows the
stack to transmit that partial segment immediately.

For a separate trial, setting `socket.no-delay = false` in
`with-benchmark-socket` in [bench-device.toit](../examples/tcpip/bench-device.toit)
enabled Nagle's algorithm on the ESP32. The peer kept TCP_NODELAY.
On channel 2 at −40 dBm the standalone build averaged 1277 bytes per
data segment. Its median upload rose to 1.622 Mbit/s and the sustained
upload reached 1.620 Mbit/s. Downloads measured 2.153 and 2.126 Mbit/s.
The service client with Nagle enabled also joined channel 2 at −40 dBm.
Its median and sustained uploads were 1.212 and 1.234 Mbit/s. Downloads
measured 1.764 and 1.686 Mbit/s. The minimum free heap during download
and upload was 68.0 and 73.4 KiB for the standalone application and 53.2
and 60.9 KiB for the service client. These single runs suggest that
coalescing helped the direct writer more than the proxied writer.
The benchmark still enables TCP_NODELAY by default.

### Memory pressure

The pressure test used the bundled application with the system service
idle. Holding 0, 32, 48, 56, 64 and finally 0 KiB in 1 KiB external arrays
gave write rates of 1555, 1015, 958, 573, 616 and 1686 kbit/s. At 64 KiB
held, free memory and largest block reached minima of 15.3 and 12 KiB.
They recovered to 80 and 76 KiB after release. Both checksums and all
50 echoes passed on the same connection. Across all seven extended runs
and this pressure test the Linux peer verified 64 connections.

## TCP buffer and ACK changes (classic ESP32, 2026-12-16)

The [two-board benchmark](../examples/tcpip/README.md) used the same
station application snapshot and the same lwIP SoftAP, reset between
firmware runs. Each run opened five connections, each carrying 256 KiB
in both directions with checksum verification and 50 single-byte echoes.
Rates and RTT are medians. Memory numbers are the lowest observed free
heap and largest contiguous block across all five rounds, in KiB.

| Station | Download (kbit/s) | Upload (kbit/s) | RTT (ms) | Download free / largest | Upload free / largest |
| --- | ---: | ---: | ---: | ---: | ---: |
| Previous Toit (`3eba49d55`) | 401 | 267 | 40.9 | 62.4 / 48 | 56.7 / 52 |
| Toit with transferable reads, revised budgets and TCP fast paths | 478 | 362 | 41.4 | 65.1 / 56 | 63.1 / 56 |

Wi-Fi variation is substantial. The final firmware ranged from 354 to
612 kbit/s down and 305 to 425 kbit/s up. An intermediate build with
the memory changes and the first ACK changes ran at 389 and 258 kbit/s
before the previous firmware was retested. The trials cannot isolate
the contribution of each change.

For context, an earlier five-round run on the same pair with the current
VM and the lwIP provider measured 280 kbit/s down and 354 kbit/s up. It
had 90.0 KiB free after association and minima of 78.5 KiB during download
and 64.0 KiB during upload. The final Toit build had 96.3 KiB free after
association and 96.1 KiB after closing each socket and collecting. The
separate runs do not establish which stack is faster on a faster link.

The [virtual benchmark](../examples/tcpip/bench-virtual.toit) ran on
Linux using the same optimized VM and benchmark source with each SDK
library revision. Four runs of five rounds per revision alternated in
ABBA order, with 4 MiB in each direction per round. Median download
rates were 193.6 and 197.7 Mbit/s, median uploads 192.0 and 198.0 Mbit/s.
These results cover direct sockets and both TCP endpoints. For an ESP32
station with a Linux peer, use the [LAN benchmark](../examples/tcpip/linux-peer.md).

The extended [pressure test](../examples/tcpip/pressure.md) used 1 KiB
external arrays. The final firmware wrote 416, 251, 186, 197, 184 and
417 kbit/s at 0, 32, 48, 56, 64 and 0 KiB held, respectively. At 64 KiB
the minimum sampled free heap was 8.9 KiB and the minimum largest block
was 4 KiB. After release these rose to 66.6 and 60 KiB. Each stage times
only 42 or 43 KiB of writes. The peer verified the entire upload.

Both boards also passed the [simultaneous radio test](../examples/tcpip/dual-wifi.md)
on the final build. With station, SoftAP and ESP-NOW open, the minimum
sampled free memory was 51.0 KiB and the smallest observed largest block
was 44 KiB. Each original link survived closure of the additional interfaces.

## Five-round comparison with the shared radio (classic ESP32, 2026-12-15)

The [SoftAP benchmark](../examples/tcpip/README.md) ran the same station
snapshot on the same board with each firmware. The peer ran stock lwIP and
was reset between runs. The station used only Wi-Fi station mode. Each
round used a new TCP connection, 256 KiB each way and 50 single-byte echoes.
The table gives median rates and median per-round mean RTT. Both peers
verified payload length and Adler-32.

| Station | Download (kbit/s) | Upload (kbit/s) | RTT (ms) |
| --- | ---: | ---: | ---: |
| lwIP | 356 | 456 | 28.2 |
| Toit with 40 KiB collection target | 498 | 436 | 42.4 |

Memory figures below are in KiB. The associated sample is taken after a
collection. The other columns report the minimum sampled after reads and
writes over all five rounds. The largest block measures how much contiguous
memory was available. Sampling can miss transient allocations.

| Station | Free after association | Free during download | Free during upload | Largest block during download | Largest block during upload |
| --- | ---: | ---: | ---: | ---: | ---: |
| lwIP | 90.0 | 78.6 | 68.7 | 68 | 60 |
| Toit | 96.5 | 57.3 | 55.4 | 36 | 44 |

Free memory after closing the socket and collecting stayed at 96.2 KiB
across the five Toit rounds. Toit had more room at idle and less during
transfers. Upload rates were close in this run. Echo latency remains higher
on Toit. Wi-Fi throughput varied across runs, particularly for lwIP.

## Memory and transmit experiments (classic ESP32, 2026-12-15)

The same station application ran against a stock lwIP SoftAP on a second
classic ESP32. Each firmware ran three rounds with 256 KiB each way, reusable
1024-byte send buffers, TCP_NODELAY, checksum verification and 50 single-byte
echoes. Rates and RTT are medians. Free memory is the minimum sampled
after reads or writes during that phase, in KiB. Short-lived allocations
between samples can be missed. Sampling is included in the timings.

| Station | Download (kbit/s) | Upload (kbit/s) | RTT (ms) | Free during download | Free during upload | Largest block during upload |
| --- | ---: | ---: | ---: | ---: | ---: | ---: |
| lwIP | 363 | 664 | 23.8 | 81.4 | 70.8 | 60 |
| Toit before tuning | 525 | 411 | 38.1 | 60.1 | 37.2 | 28 |
| Toit with shared radio and 40 KiB hard limit | 535 | 429 | 38.5 | 72.4 | 64.6 | 56 |

These exploratory runs used an earlier benchmark with different sampling
and timing. The shared-radio run used the station alone and preceded the
single-interface compatibility and teardown adjustments.

The experimental 40 KiB hard limit exhausted the system process during
a 256 KiB transfer with both interfaces and ESP-NOW open, despite 64 KiB
of free system memory. The next revision used 40 KiB as a collection
target and let a larger live set grow up to the original boot-time ceiling
(at most 64 KiB). Without PSRAM it limits dynamic TX buffers to eight and
reduces static RX buffers to six if that covers the block-ACK window.

An instrumented build submitted 1,431 frames through
`esp_wifi_internal_tx_by_ref`. The driver took zero buffer references
and reported no waits for TX buffers. The firmware retains the synchronous
TX call and borrows RX frames. The experiment covered the classic ESP32
without PSRAM.

## SoftAP measurements (classic ESP32, 2026-12-15)

A classic ESP32 station joined a second classic ESP32 running the stock
lwIP SoftAP. Each station firmware ran five rounds of 256 KiB downloads,
256 KiB uploads and 50 single-byte TCP echoes. Both peers checked payload
lengths and checksums. The table gives medians.

| Station firmware | Download | Upload | TCP RTT |
| --- | ---: | ---: | ---: |
| Toit stack, copy received frames | 576 kbit/s | 419 kbit/s | 38.1 ms |
| Toit stack, borrow received frames | 576 kbit/s | 415 kbit/s | 38.8 ms |
| lwIP | 567 kbit/s | 543 kbit/s | 27.3 ms |

Borrowing removed the driver-to-Toit frame copy. TCP throughput was
essentially unchanged in this setup.

The ESP32-C6 also passed Wi-Fi scan, DHCP, five integrity-checked transfers
in both directions and a 512-byte UDP echo against the stock SoftAP. The
C6 medians were 2.43 Mbit/s down, 1.32 Mbit/s up and 14.5 ms TCP RTT.
Two classic ESP32s running the Toit stack passed DHCP, scanning while
associated, TCP transfer and UDP echo using the Toit SoftAP provider.

In a separate test, both classic ESP32s enabled TCP keepalive through the
network service. They completed three 256 KiB transfers each way with
payload checks and reusable external send buffers, 50 TCP echoes per
connection and a 512-byte UDP echo. The medians for that pair were
441 kbit/s down, 444 kbit/s up and 50.3 ms RTT. Both endpoints ran the
Toit stack, so the setup differs from the stock SoftAP comparison above.
This run preceded the final listener overflow, PMTU tail repair and UDP
transmit changes. Those changes passed host tests and firmware builds.

Two classic ESP32s also ran the dual-stack provider with `--ipv6` on
the station and SoftAP. After scanning and DHCPv4, they used link-local
IPv6 for two integrity-checked 256 KiB transfers each way, TCP keepalive,
50 single-byte echoes per connection and a 512-byte UDP echo.

| IPv6 run | Download | Upload | TCP RTT |
| --- | --- | --- | --- |
| 1 | 261 kbit/s | 355 kbit/s | 70.4 ms |
| 2 | 292 kbit/s | 320 kbit/s | 81.7 ms |

These device runs preceded the last reactor instrumentation cleanup,
DNS selection and router MTU updates. Host tests and firmware builds
cover those final changes.

## Historical measurements (classic ESP32, 2026-09-23)

The original `examples/tcpip/bench-peer.toit` on Linux and `bench-device.toit` on
the board, 256 KiB each way over Wi-Fi, TCP buffers 5840/5840 like lwIP:

| Firmware | Download | Upload | TCP RTT | Free heap after |
| --- | --- | --- | --- | --- |
| lwIP (`make esp32`) | 2.5-3.2 Mbit/s | 4.0-4.3 Mbit/s | 5.7 ms | 58-62 KB |
| Toit stack, first run | 0.3-0.6 Mbit/s | 0.5 Mbit/s | 21 ms | 16-33 KB |
| Toit stack, native checksum, driver-buffer ring | 1.2-1.4 Mbit/s | 0.55 Mbit/s | 24 ms | 17-30 KB |
| Toit stack, fast paths, templates, 5840-byte reads | 1.8-1.9 Mbit/s | 0.9-1.0 Mbit/s | 18-20 ms | 35-38 KB |
| Toit stack, pooled chunks, 2920-byte reads, 48 KB system heap cap | 1.2-1.3 Mbit/s | 0.85-0.9 Mbit/s | 21-24 ms | 42 KB |
| Toit stack, linked-list chunk queues, 5840-byte reads, no modem sleep (final) | 1.9-2.1 Mbit/s | 0.96-0.98 Mbit/s | 17 ms | 36 KB (46 KB settled) |

What the numbers mean:

- The ESP32 interpreter is 80-100x slower than the host per operation
  (a method call ~1.5 us, a `PacketView` ~8 us, a large-integer operation
  ~6 us because 32-bit sequence numbers do not fit a Smi). The receive path
  costs ~0.7 ms per in-order data segment, the send path ~0.8 ms per
  segment, a pure ACK ~0.2 ms, and `esp_wifi_internal_tx` ~0.45 ms per
  frame; lwIP does the same work in well under 0.1 ms. The host kernel's
  view (`ss -tin dst <device>`) shows the peer is receive-window limited
  ~99% of the time: throughput is window / (RTT + our processing).
- Memory dominates the rest. Every proxied read or write allocates in the
  system process, and Toit only collects a heap once it has doubled, so
  without a heap cap the system process grows to 14 pages and the Wi-Fi
  driver's dynamic buffers fail (`ESP_ERR_NO_MEM`, dropped acknowledgments,
  peer retransmissions). The cap trades GC time for headroom.
- Each proxied socket call is an RPC to the system process (about 3 ms on
  the ESP32, 0.14 ms on the host). Read results of 5840 bytes halved the
  RPC count but are external allocations on 32-bit targets and fragmented
  the heap.
- Wi-Fi modem power save adds tens of milliseconds of latency variance
  (ping averages 60-90 ms on the Toit-stack firmware versus 16 ms with
  lwIP, minimum 6 ms versus 2.5 ms).
- Qualification so far on the classic ESP32: Wi-Fi association, DHCP, DNS,
  Jaguar over the stack, HTTPS (TLS 1.2 with the common root set:
  `https://toit.io/` 194 KB in 3.5 s, `https://www.google.com/` 89 KB in
  2.3 s), a 100-round HTTPS soak on one keep-alive connection (0.75 s per
  89 KB, free heap stable at ~50 KB). Opening a fresh TLS connection per
  round exposed the cost of TIME-WAIT connection objects (fixed by
  compact entries); after the fix a 100-round fresh-connection soak
  passed. UDP echo to the host (16, 512 and 1400 bytes, 20 each) had no
  loss and 18-20 ms round trips. A Wi-Fi loss shorter than 30 s is
  transparent to sockets; a longer one or a new address aborts them.
- The ESP32-S2 with Jaguar resident idles at about 20 KB free with the
  Toit stack (lwIP: 16 KB), but a Jaguar program upload runs the system
  process out of memory: the socket path needs 10-15 KB of transient heap
  (receive chunks, read results, RPC buffers) that lwIP's C pools already
  account for. A smaller read chunk (2920) and a 32 KB heap cap did not
  suffice; the S2 needs a leaner Jaguar/provider memory budget.

## Open work before replacing lwIP by default

1. Throughput: per-segment interpreter cost is the limit. Remaining ideas,
   in order of expected gain: keep sequence numbers relative to the ISN so
   they stay small integers; move frame transmission off the interpreter
   thread; fewer allocations in the proxied read/write RPC path.
2. Memory: fit the ESP32-S2 with Jaguar; choose the system heap cap from
   data; decide the read chunk size (2920 in-heap versus 5840 external).
3. Device qualification on both boards with the new provider: Wi-Fi
   connect, DHCP, HTTP/TLS clients, reconnection; run the existing HTTP,
   TLS, MQTT and CoAP consumer tests over the provider.
4. Add upward path MTU probing and aging, and qualify the listener
   overflow fallback under sustained load on hardware.
5. Physical Ethernet drivers (ESP32 EMAC and W5500) and the remaining ESP32 variants.
6. Independent review of the parsers and TCP sequence handling.
