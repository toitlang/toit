# Toit TCP/IP stack: status

**Parked (2026-09-29).** The ESP32 firmware stays on lwIP. On the classic
ESP32 the Toit stack reached about two thirds of lwIP's download rate, a
quarter of its upload rate, three times its TCP round-trip time, and
used roughly 20 KB more heap; the ESP32-S2 with Jaguar does not fit. The
limit is structural: per-segment work runs in the interpreter, which is
80-100x slower per call than on the host. The last soak (146 fresh HTTPS
connections with the raw Wi-Fi watchdog) did not reproduce the radio
stall seen earlier but had 8 rounds fail with `MALLOC_FAILED`. General
VM, library, TLS and ESP32 fixes found during this work were split out as
separate pull requests. This branch (`tcpip-lean`) is kept so the work
can be revived, for example for targets without a usable C stack.

Updated: 2026-09-23

The stack lives in `lib/net/tcpip`. The design is described in
[`toit-tcpip-stack-design.md`](toit-tcpip-stack-design.md).

## What exists

| Module | Content |
| --- | --- |
| `stack.toit` | Synchronous protocol core: Ethernet, ARP, IPv4 (routing, fragmentation, reassembly), ICMP, UDP, TCP glue, DHCP glue, IGMP glue. |
| `tcp.toit`, `tcp-listener.toit` | TCP with pooled chunk queues for send/receive, header prediction fast path, per-connection header templates, RFC 5961 checks with challenge-ACK throttling, NewReno with limited transmit, receiver SACK, delayed ACK, Nagle, SWS avoidance, persist, keepalive, compact TIME-WAIT entries with reuse, bounded half-open table. |
| `dhcp4.toit`, `dhcp4-server.toit` | DHCP client (first offer, one ARP probe, hostname, renew/rebind) and a small SoftAP server. |
| `igmp.toit`, `udp.toit` | IGMPv2 host with v1 compatibility; UDP endpoints with broadcast, multicast, shared bindings. |
| `neighbors.toit`, `deadline-queue.toit`, `effects.toit` | ARP cache with per-entry queue and LRU eviction, indexed min-heap timers, typed effects. |
| `network.toit` | `StackNetwork`: a `net.Interface` running the core on one reactor task with ordinary blocking sockets. |
| `raw-wifi.toit`, `tap.toit`, `virtual_link.toit` | Links: ESP32 raw Wi-Fi (`src/resources/raw_wifi_esp32.cc`), Linux TAP, in-memory virtual link. |
| `system/extensions/esp32/wifi_tcpip.toit` | The Wi-Fi network provider used when firmware is built with `make esp32-tcpip`. |

Tests: `tests/tcpip-*-test.toit` cover the core, TCP (including lossy
transfers), DHCP, multicast, the socket layer over a virtual link, the
proxied network service, and the RFC 9293 conformance corpus in
`tests/conformance` (6 scenarios pass; 11 documented expected failures are
listed in `tests/tcpip-conformance-test.toit`).

## Design rules

- The core never allocates defensively against out-of-memory. A provider
  that runs out of memory fails like any other process; the system restarts
  it. Every transition is "allocate, then mutate, then emit effects".
- Received frames are copied once into ordinary Toit byte arrays. No driver
  buffers are pinned.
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

## Measurements (classic ESP32, 2026-09-23)

`examples/tcpip/bench-peer.toit` on a Linux host and `bench-device.toit` on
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
4. Expose keepalive through the socket API; SYN cookies under half-open
   exhaustion; PMTU probing; return to LISTEN on a new SYN in SYN-RECEIVED
   (conformance corpus finding).
5. Ethernet link (`esp_eth`) and the remaining ESP32 variants.
6. Independent review of the parsers and TCP sequence handling.
