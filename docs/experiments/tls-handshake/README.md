# Experiment with TLS handshake services on ESP32

Can a container authenticate a TLS connection, transfer the negotiated state to the application, and exit before HTTP sends its first request? Both the native SDK and Christian’s Toit TLS implementation did this successfully in ESP32 QEMU with OpenETH. The service reduced duplication across apps at the cost of higher peak RAM use.

The experiment ran on 20 December 2026 using a local TCP/IP development branch. All sizes below are KiB (1,024 bytes) unless otherwise specified. The [recorded samples](results/samples.csv) can be analyzed directly on master. Booting the experiment requires the separate TCP/IP revision described below.

## Recommendation

Keep the local wrapper as the default. A separate service pays off in flash for enough independent clients or a large shared trust store. Starting a provider for each handshake recovered the idle heap, but also produced the highest peak memory use. For devices close to their memory limit, consider admitting one handshake at a time and keeping a warm provider for bursts. This benchmark did not test a warm timeout or concurrent callers.

## RAM

Each number is **free** system-wide 8-bit heap. Higher is better. The low column covers the interval from before the TCP connect through establishment of the TLS record layer, including provider startup and shutdown where applicable. Open is after two verified requests with the connection still open.

| Backend | Handshake location | Idle | Median low | Worst low | Open | After close |
|---|---|---:|---:|---:|---:|---:|
| SDK TLS 1.2 | App | 117.2 | 82.5 | 82.5 | 112.7 | 116.9 |
| SDK TLS 1.2 | Resident | 108.2 | 71.9 | 68.5 | 103.6 | 107.8 |
| SDK TLS 1.2 | On demand | 117.2 | 64.8 | 61.0 | 112.7 | 116.9 |
| Toit TLS 1.3 | App | 117.6 | 94.6 | 90.6 | 109.1 | 117.4 |
| Toit TLS 1.3 | Resident | 108.6 | 78.6 | 77.1 | 99.4 | 107.6 |
| Toit TLS 1.3 | On demand | 117.7 | 73.9 | 71.5 | 109.1 | 117.3 |

The resident provider consumed about 9 KiB before the first connection. Relative to local TLS, the median setup low was 10.6 KiB lower for resident native TLS and 16.0 KiB lower for resident Toit TLS. Starting on demand widened these differences to 17.7 and 20.7 KiB respectively. The numbers include IPC, scheduling, allocations and GC. They do not isolate the cost of a stack.

The lowest point can occur after establishment. For the local Toit implementation, median minimum free memory through the entire request and close cycle was 90.6 KiB. For the other five cases it matched the median setup low to one decimal place. Reclaimed bytes do not guarantee a large contiguous allocation. After close, the median largest free block was 108 KiB locally and 88 KiB for on-demand native TLS.

## Flash

These are complete ESP32 app partition binaries, including the VM, system image and alignment. The 4 MiB emulator disk has a constant length. The **tested branch** padded the DROM extension to 64 KiB. [#3433](https://github.com/toitlang/toit/pull/3433) removed this rule on master. These totals and OTA fit conclusions apply only to the tested branch. For comparisons across firmware packers, use the individual image sizes below. Each configured OTA slot holds 1,664 KiB. Larger rows are size experiments only. Only the single-app layouts were booted.

| Backend | Layout | 1 app | 2 apps | 3 apps | 4 apps |
|---|---|---:|---:|---:|---:|
| SDK TLS 1.2 | Local | 1572.7 | 1636.7 | 1764.7 | 1828.7 |
| SDK TLS 1.2 | Resident or on demand | 1636.7 | 1700.7 | 1764.7 | 1828.7 |
| Toit TLS 1.3 | Local | 1589.7 | 1653.7 | 1781.7 | 1909.7 |
| Toit TLS 1.3 | Resident or on demand | 1653.7 | 1717.7 | 1781.7 | 1845.7 |

The individual relocated images below explain why a small change in application code can shift the crossover. Counts exclude the common system image and registration metadata. Extra apps are separately embedded copies of the benchmark client with boot disabled. This models independent programs of the same size.

| Backend | Local app | Resident client | On-demand client | Shared provider |
|---|---:|---:|---:|---:|
| SDK TLS 1.2 | 80 | 68 | 72 | 48 |
| Toit TLS 1.3 | 116 | 80 | 80 | 92 |

The SDK VM itself is shared across containers. With native TLS enabled it occupied 1,348,256 bytes before system and app images. Disabling native TLS reduced it to 1,300,160 bytes, a saving of 48,096 bytes. Both builds retained the SDK crypto primitives. The larger local Toit client in this workload more than consumed that saving.

### Additional public roots

Flash-only builds added public roots to the lab root. These results are for **two** independently embedded clients. Both provider lifetimes gave the same padded size.

| Backend and bundle | Local | Shared | Shared minus local |
|---|---:|---:|---:|
| SDK common roots | 1700.7 | 1700.7 | 0 |
| SDK all roots | 1956.7 | 1828.7 | −128 |
| Toit compact Web PKI anchors | 1717.7 | 1717.7 | 0 |

All these two-client images exceed this OTA slot. For an installation using separate program storage, compare the relocated images instead. The full SDK bundle increased each local app from 80 to 216 KiB. The corresponding provider was 188 KiB plus 68 or 72 KiB per client. Sharing just the trust store would be worth measuring before standardizing a handshake protocol.

## What ran

- Three independent boots per layout and three fresh connections per boot. Each connection carried two HTTP/1.1 GETs. The guest verified the status and every byte of both 1,024-byte bodies. All 54 handshakes and 108 requests succeeded. Each guest ran one app. The QEMU guests used separate loopback ports.
- The system container ran the Toit TCP/IP OpenETH provider. The app retained its TCP socket. In service mode it drove the provider with a flight of outgoing bytes and one complete incoming TLS record per step, keeping any read-ahead in the app. No plaintext HTTP request went through the handshake provider.
- The resident container starts at boot. The on-demand image has trigger `none`. The app looks it up, calls `containers.start` on first wrap, waits for service discovery and stops the container synchronously before attaching the record layer. This exercised explicit activation on a TLS request, with no change to the system discovery broker. Each on-demand boot logged three provider starts.
- Native TLS used mbedTLS for negotiation and the SDK symmetric record implementation for data. The prototype checks that handoff was available. TLS 1.3 used Christian's client handshake and `Socket.with-handshake`. The server negotiated ECDHE-ECDSA-AES128-GCM-SHA256 for TLS 1.2 and TLS_AES_256_GCM_SHA384 for TLS 1.3. Both used P-256 and a generated test root, intermediate and leaf. Compare placement within each backend. Protocols, suites and implementations differ.
- The test server runs locally under Python/OpenSSL. No session tickets, resumption, client authentication, negotiated record-size limit or Internet dependencies were used during measurements. The guest uses a test hostname with a private test CA. The Toit path permits an unsynchronized clock. ESP-IDF has certificate date checks disabled in this build. No trust bypass for chain or hostname was requested.
- The heap patch counts the allocator's remaining bytes when each heap unlocks, with a reset before each round. The stock compact allocator reports zero in the minimum field. The system value sums per-heap minima, which can occur at different times and therefore give a conservative estimate. Phase samples request GC in the client and wait briefly to let other tasks run. These data describe relative memory pressure. Latency was outside the scope of the experiment. OpenETH, QEMU, one short chain, and the absence of a Wi-Fi radio limit extrapolation to physical boards.
- This prototype is for benchmarking only. Its one-client provider and selector assume an isolated guest. It passes traffic state through RPC, has no trusted provider pinning or multi-client admission queue, and relies on internal APIs. Do not deploy the test protocol on devices with untrusted containers.

## Data

[Samples in bytes](results/samples.csv) contain all 54 rounds. [Main flash measurements](results/flash.txt), [additional counts](results/extra.txt) and [root sizes](results/roots.txt) list total binary bytes, used extension bytes, padding and individual relocated image lengths in order. The first image is the system with container metadata. The layout names in the samples are `local` for the application, `remote` for the resident provider and `dynamic` for the on-demand provider. The `setup_cost` column records the decrease in available heap between the start of each round and the low watermark during setup.

To reproduce the RAM table without an SDK or emulator, run the following command from this directory.

```sh
python3 bench/summary.py results/samples.csv
```

## Reproduction

The tested SDK was a local TCP/IP checkout at `02ecb74b7bc7baf5f5cbe7ae34b1365362424436` with ESP-IDF at `1f96fd11de2b3724719ee4192ea21b7d05babf4e`. **The TCP/IP revision was unpublished at the time of this experiment.** It supplies the OpenETH provider and Toit network stack. Set `TCP_REPO` to a clone containing that commit. The benchmark does not include that branch's other changes.

Use Linux, ESP-IDF 5.4 tools, Python with the cryptography package and Espressif QEMU for Xtensa. These measurements used the November 9, 2026 Espressif 9.2.2 build. The scripts use the first matching QEMU under `~/.espressif/tools/qemu-xtensa` unless `QEMU_SYSTEM_XTENSA` is set.

The commands below are for Bash from this directory in a full Git checkout. They apply the native TLS switch from [#3432](https://github.com/toitlang/toit/pull/3432) to a temporary clone. The zero-context diff accommodates changes to borrowed pointers in the TCP/IP branch. The two benchmark patches add heap instrumentation to the scheduler and the compact allocator.

```bash
set -eo pipefail
lab=$PWD
repo=$(git rev-parse --show-toplevel)
work=$(mktemp -d)
git clone --no-hardlinks "${TCP_REPO:?Set TCP_REPO to the experimental checkout}" "$work/sdk"
cd "$work/sdk"
git checkout --detach 02ecb74b7bc7baf5f5cbe7ae34b1365362424436
git submodule update --init --recursive third_party/esp-idf
switch=53f488b235c69659ae6bc43c6bc77217a33f6c98
git -C "$repo" diff "$switch^" "$switch" -- . ':!src/primitive_crypto.cc' | git apply -
git -C "$repo" diff -U0 "$switch^" "$switch" -- src/primitive_crypto.cc | git apply --unidiff-zero -
git apply "$lab/sdk.patch"
git -C third_party/esp-idf apply "$lab/idf.patch"
cp -R "$lab/bench" .
IGNORE_SUBMODULE=1 IGNORE_GIT_TAGS=1 make sdk
(cd bench && bash prepare.sh)
bash bench/fw.sh y n
cd bench
bash build.sh native toit
REPEATS=3 python3 run.py
python3 summary.py
python3 flash.py native-local native-remote native-dynamic toit-local toit-remote toit-dynamic
bash roots.sh
python3 extra.py
```

[prepare.sh](bench/prepare.sh) creates the Toit sources from the templates, fetches pinned packages, and adds keep-alive forwarding to the TLS 1.3 socket for the experimental TCP interface. A fresh run generates new test certificates and keys, so small size and memory variations are expected. Keep the generated `out/key.pem` private. The summary script checks phase order, successful completions and provider start counts before writing `out/samples.csv`.
