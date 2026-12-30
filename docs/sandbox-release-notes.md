# Sandbox release notes

What changes for someone who upgrades to this branch. Each item names the
option, flag or error as it appears in the code; the details are in
docs/sandbox-policy.md, docs/sandbox-guarantee.md and
docs/format2-migration.md.

## Building and installing

- **Sandbox support is a build option, `TOIT_SANDBOX`.** On devices it is
  the Kconfig option `CONFIG_TOIT_SANDBOX` (needs `TOIT_VERIFIED_CORE`) and
  defaults to off; it costs about 35 KB of flash and 2.8 KB of static RAM on
  the classic ESP32. Host builds (CMake `-DTOIT_SANDBOX=ON|OFF`) have it on
  by default. Without it, every untrusted start and launch fails with
  `SANDBOX_NOT_SUPPORTED`, and so does every untrusted install that reaches
  the VM (an image identical to one an earlier firmware with sandbox
  support installed is not written again, and its containers cannot
  start); trusted containers are not affected.
  Firmware that runs third-party code must set `CONFIG_TOIT_SANDBOX=y`
  (docs/sandbox-policy.md, "Firmware without sandboxes").
- **Untrusted programs must be in bytecode format 2.** The host flag
  `-Xuntrusted_format1` and the variable `TOIT_UNTRUSTED_FORMAT1` are
  removed. An untrusted format-1 program is refused at install, spawn and
  launch with `FORMAT_2_REQUIRED`, in every build.
- **The image format tag is now `TBC3`.** Images built by an earlier
  version are refused where programs start, with "bytecode format TBC2 is
  not supported by this VM; recompile" (the tag letter in the message is
  the one of the image). Recompile with the SDK that matches the firmware.
  The compiler flag is still `-Xbytecode_format=2`.
- **A verified image must be reinstalled after a firmware update that
  changes the verification epoch.** An install-time verdict is valid only
  for the epoch (`verified/verification-epoch.cmake`) of the firmware that
  computed it. After an update with another epoch, the installed untrusted
  container does not start: it fails with `VERIFICATION_FAILED`, and the
  console prints "untrusted image: verdict of verification epoch XXXXXXXX,
  not YYYYYYYY: reinstall it". The image stays installed until it is
  reinstalled or removed.
- **The Xtensa firmware (classic ESP32, ESP32-S3) with the verified core
  needs the `toit-esp` Rust toolchain.** The RISC-V chips (ESP32-C6, H2)
  need only the Rust target `riscv32imac-unknown-none-elf`. See docs/xtensa-rust-toolchain.md.

## What a sandbox may do

- **A sandboxed container may only use the services on its list.** The
  default list is empty: besides service discovery and printing (which every
  sandbox may use) it discovers and opens no service. Give the services at
  start: `containers.start image-id arguments --untrusted
  --services=[Service.SELECTOR, "uuid"]`. `--services="all"`
  (`ContainerService.ALL-SERVICES`) allows every provider that accepts
  sandboxed clients. The list does not restrict trusted containers. Opening
  a service that is not on the list fails with `PERMISSION_DENIED`.
- **Providing services is a privilege** of the launch policy; a sandbox
  without it cannot provide services (`--may-provide-services`).

## Memory

On devices a sandbox has a heap quota (default 128 KB) and also leaves part
of the system heap free. Three levels of free system heap, from the top
(Kconfig, default in KB; `CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB` = 0 turns all
three off; none has an effect without `TOIT_SANDBOX`):

| Level | What stops there | Kconfig | Default |
|---|---|---|---|
| floor + headroom + start | a sandboxed container does not start (`QUOTA_EXCEEDED`) | `CONFIG_TOIT_SANDBOX_START_KB` | 16 |
| floor + headroom | sandbox heaps stop growing (`OUT_OF_MEMORY` in the sandbox) | `CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB` | 16 |
| floor | messages queued at a sandbox or sent by one are refused (`QUOTA_EXCEEDED`) | `CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB` | 16 |

- **Exit code 243 (`containers.EXIT-EVICTED`):** the system stopped the
  sandbox because a request of trusted code (a WiFi connect, a container
  start) or an operation of the system ran out of memory. Sandboxes lose
  first, the one reserving the most memory first. The system does not
  restart it; that is up to its trusted owner.
- **Exit code 244 (`containers.EXIT-REPLY-LOST`):** the VM ended the
  sandbox because an RPC reply to it could be neither delivered nor replaced
  by an error reply (its mailbox or the memory floor refused it). Before,
  its call waited forever.
- **Restart delay:** a program whose sandboxed runs keep dying after running
  out of memory is started again only after a delay: 1 s after such a run,
  doubling for each such run in a row up to 32 s, reset after 60 s without
  one. Each refused start prints `[sandbox start refused: ...]`. Trusted
  containers are not affected.
- **The boot container running out of memory at start restarts the
  device** (the system ends with exit value 1, no retry), so that a firmware
  that is not validated yet is rolled back. Before, such a container was
  refused and the device kept running without it. Other starts of a
  container fail with `OUT_OF_MEMORY` instead.
- A WiFi connect that fails for lack of memory fails the call instead of
  restarting the device, and stops sandboxes first.

## Experimental

- **Sandbox network service.** Sandboxes cannot call socket, TLS or DNS
  primitives and the network service refuses them. The network is offered
  by an installable trusted container, `services/sandbox_network/main.toit`,
  with two services (TCP/TLS streams, and HTTP requests). A sandbox needs
  it on its service list (or `--services="all"`). It is experimental. Its
  tests (`tests/sandbox/net/`) run on the host; on a classic ESP32 (no
  SPIRAM) a sandboxed client ran 30 minutes without dying (about 28 KB/s
  over sockets and 31 KB/s over HTTP for 16 KB bodies, the host-list
  policy enforced every time); a second sandboxed workload next to it
  does not fit in that memory, and a WiFi drop while a socket holds
  received data crashed the device once (an ESP-IDF buffer freed after
  the WiFi interface was gone; not fixed). On such small devices the
  provider runs a "small" profile by default (2 connections in total,
  1 KB chunks, one read buffer per connection, no new connections below
  20 KB of free memory); it gives connections back when they end even
  if a sandbox short of memory loses its close, reopens the network after
  the WiFi was closed and closes it when idle (30 s). `read-all` on an
  HTTP response body is bounded (8 KB by default, `sandbox-http.open
  --read-all-limit`; larger bodies throw `BODY_TOO_LARGE`, read them in
  chunks). The service's calls changed (stream opens carry a token):
  providers and client libraries of this release only work with each
  other. See docs/sandbox-policy.md, "Network access (experimental)".
- **TLS through the sandbox network service on a classic ESP32** (tested
  on the device, experimental). The provider runs TLS for the sandbox (the
  sandbox has no TLS primitives) with the roots the sandbox brings; a
  sandbox without roots gets `TLS_NO_ROOTS`. Both variants work: 256 KB and
  1 MB HTTPS downloads arrived intact at about 32-37 KB/s (plain TCP 42-58
  KB/s), a handshake took about 0.5 s to a local server and 1.9 s to a
  public site, and the host-list policy, "all", the certificate check
  against the brought roots and the isolation of the sandboxes' roots held
  on the device. Memory: a handshake takes about 25 KB for under a second
  (mbedTLS and its record buffers, outside any heap quota), a session
  afterwards about 8 KB more than a plain connection; the provider refuses
  TLS below 32 KB free and keeps its heap at 24 KB on such devices; 50
  connections per variant leaked nothing. **Limit:** with the WiFi up there
  is no room for the sandboxed client's heap to grow during a TLS session:
  on the default firmware most downloads ended with `OUT_OF_MEMORY` in the
  sandbox (caught by it; never a system out-of-memory or reset in 20 runs);
  with 6 WiFi RX buffers instead of 10 all succeeded. Two TLS sessions, or a
  TLS client next to another sandboxed workload, do not fit. A server
  certificate signed by the repository's Toitware test CA fails on the
  device (it works on the host; open).
