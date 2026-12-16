# Can moving external byte arrays recover pages?

This experiment uses the [TCP pressure station](../pressure.md) on a classic
ESP32 with internal RAM and cmpctmalloc. It has two parts.

* A host replay works out which 4 KiB pages the allocator could recover by
  moving only a known set of application buffers. The VM never relocates them.
* A Toit control stores four 1 KiB slices on each 4 KiB external array.
  The application owns every view. It actually copies the survivors into
  fewer pages, updates their views and requests GC.

## Testing the built-in VM pool

Use the stock peer and the normal station firmware from the
[pressure benchmark](../pressure.md). From the repository root, generate
the workload with the block size to test.

```sh
mkdir -p build/txperf
python3 examples/tcpip/evacuation/station.py 1024 --vm >build/txperf/station.toit
```

Compile and install `build/txperf/station.toit` in place of
`softap-pressure-station.toit`. Repeat with 512. This mode needs no
patch or host replay. It checks markers across collections and prints
`SOFTAP_POOL` with process reserved bytes and the system's largest free
block after settling. Stages 4 and 5 bracket the drop from 64 to 32 KiB.
Check for `SOFTAP_PRESSURE_DONE` at the end.

## Reproducing the original experiment

Use a dedicated pair of boards. Prepare the stock lwIP SoftAP peer and the
private Wi-Fi asset as in the [benchmark instructions](../README.md). Leave the
peer running. Start at the repository root with a clean VM source tree.
The patch temporarily disables pooling, replaces the ESP32 serial heap
report primitive and tags VM finalizer allocations. Keep the experiment firmware separate from
normal builds.

```sh
PROBE=examples/tcpip/evacuation
mkdir -p build/txperf
git apply "$PROBE/probe.patch"
make esp32-tcpip
cp build/esp32-tcpip/firmware.envelope "$BENCH_DIR/probe.envelope"
git apply -R "$PROBE/probe.patch"
make esp32-tcpip
```

If the first build fails, reverse the patch before resuming normal development.
Set `STATION_PORT` to the station's serial port. Generate the source in
`build/txperf` so its relative imports resolve. Use the same host SDK as the
firmware. Keep the credential-bearing envelopes in the private benchmark directory.

```sh
TOIT=build/host/sdk/bin/toit
python3 "$PROBE/station.py" 1024 >build/txperf/station.toit
"$TOIT" compile -O2 -Werror --snapshot -o "$BENCH_DIR/station.snapshot" build/txperf/station.toit
"$TOIT" tool firmware -e "$BENCH_DIR/probe.envelope" container install \
  --assets="$BENCH_DIR/wifi.assets" -o "$BENCH_DIR/station.envelope" \
  bench-station "$BENCH_DIR/station.snapshot"
"$TOIT" tool firmware -e "$BENCH_DIR/station.envelope" flash --port="$STATION_PORT"
```

Capture **one boot** of the station console at 115200 baud in `$BENCH_DIR/run.log`.
Check for `SOFTAP_PRESSURE_DONE` separately. The extended run can time out.
Use Python 3.9 or later.

```sh
python3 "$PROBE/analyze.py" 1024 "$BENCH_DIR/run.log"
python3 -B -m unittest discover -s "$PROBE"
```

| Generator arguments | Replay block bytes | Application load in KiB |
| --- | ---: | --- |
| `512`, `1024` or `4096` | Same as generator | 0, 32, 48, 56, 64, 32, 0 |
| `1024 --churn` | 1024 | 0, 32, 48, 56, 28, 0 |
| `1024 --packed` | 4096 | 0, 32, 48, 56, 64, 32, 0 |

At the first decrease the program drops odd-indexed buffers and forces GC.
In the packed run, captures 5 and 6 bracket the copy of the remaining 32 KiB.
The analyzer reports backing storage, so `held_kib` stays at 64 until capture 6.
The station checks per-slice markers and copies in ascending order to avoid
overwriting unread data. The first slice stays put. The copy, GC, settling
periods and serial reports fall outside the timed writes.

## Reading the replay

The probe takes allocator snapshots after settling, before each upload stage.
It matches physical addresses against the live test list during the primitive.
All other allocations, including other external arrays, Wi-Fi buffers, finalizers
and the Toit heap, remain fixed. The probe records relative offsets, extents
and allocation classes in 3584 bytes of RTC RAM. It prints after releasing
allocator locks. No payloads are read. The analyzer checks record offsets,
counts, overflow and a per-snapshot checksum. If the serial link dropped bytes,
repeat the run or select an independent intact snapshot with `--stage N`.

* `free` includes the headers of free chunks. `largest` is the maximum raw
  free payload or page run in bytes. Bucket rounding can reduce the size of
  a successful allocation. The benchmark's heap minima are sampled later.
* `pages` counts whole free pages. `holes` counts empty destination slots
  for this block size. A 1024-byte allocation needs an 8-byte header and
  each arena needs 24 bytes for its prefix and trailing sentinel.
* `candidates` counts single-page arenas occupied only by held buffers and
  free space. `finalizer_only` counts additional such arenas blocked solely
  by VM finalizer nodes. Other arenas can supply holes but cannot be released.
* `gain` is the maximum extra pages using existing holes. Releasing a page
  costs one slot per live buffer plus every empty slot on that page, since
  those slots cease to be destinations. The cheapest pages maximize the count.
  `repack` also allows shuffling buffers inside partly occupied arenas, combining
  adjacent free and movable extents before counting slots.
* `run_before` and `run_after` are the longest contiguous runs of whole pages
  in bytes, optimizing for run length independently of page count. A 4096-byte
  allocation occupies a whole page directly. Moving it can join runs but
  consumes one other free page.

The model assumes exact placement within the same internal RAM pool, uniform
block sizes and the allocator layout in this checkout. It holds arena boundaries
fixed. It omits copy cost, concurrency, new metadata, driver-specific allocation
constraints and any future changes in allocation order. A replay result is a
placement opportunity. Only the packed control measures live compaction.
