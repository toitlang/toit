# ESP32 SoftAP TCP benchmark with application memory pressure

Use the stock lwIP SoftAP peer and `wifi.assets` from the
[SoftAP TCP benchmark](README.md). Leave the peer running and flash
`softap-pressure-station.toit` on the station. To compare firmware versions,
use the same boards, peer, Wi-Fi channel and application pressure settings.

Run from the repository root with `BENCH_DIR` set to the directory containing
the existing Wi-Fi asset and `STATION_PORT` set to the station's serial port.
Set `BASE_ENVELOPE` to the firmware under test and use the matching host SDK.

```sh
TOIT=build/host/sdk/bin/toit
BASE_ENVELOPE=build/esp32-tcpip/firmware.envelope
"$TOIT" compile -O2 -Werror --snapshot -o "$BENCH_DIR/pressure.snapshot" \
  examples/tcpip/softap-pressure-station.toit
"$TOIT" tool firmware -e "$BASE_ENVELOPE" container install \
  --assets="$BENCH_DIR/wifi.assets" -o "$BENCH_DIR/station-pressure.envelope" \
  bench-station "$BENCH_DIR/pressure.snapshot"
"$TOIT" tool firmware -e "$BENCH_DIR/station-pressure.envelope" flash --port="$STATION_PORT"
```

Capture the station console through `SOFTAP_PRESSURE_DONE`. The station
downloads 256 KiB and then uploads 256 KiB over the same TCP connection. The
receiver in each direction verifies the Adler-32 checksum. The station reuses
a single 1024-byte send buffer and checks the peer's upload acknowledgment
and 50 echoes before reporting success.

The upload is divided into five stages of 51 or 52 KiB. The station holds
0, 24, 40, and 48 KiB in 1024-byte external arrays, then drops the references
and requests garbage collection for the final 0 KiB stage. Lower the three
intermediate values in `PRESSURE-KIB` and rebuild for tighter targets. Each stage
waits 300 ms before timing so the firmware can sample the new heap conditions.

To explore fragmentation, try `PRESSURE-KIB ::= [0, 32, 48, 56, 64, 0]`
and vary `PRESSURE-BLOCK-BYTES` between 512, 1024 and 4096. Each stage's
allocation must be a whole number of blocks. The extended test can exhaust
the heap or time out, so use a dedicated test device.

The [evacuation experiment](evacuation/README.md) measures which pages
could be released by moving the surviving arrays. It also tests a Toit
implementation that packs four 1 KiB slices onto each 4 KiB backing page.

`SOFTAP_PRESSURE_UPLOAD` gives the held bytes and the rate at which the
station writes the stage to TCP, in decimal kbit/s. The receiver acknowledges
the complete upload after the last stage. The corresponding `SOFTAP_HEAP`
line has `phase=upload-<stage>` and reports the lowest sampled free system
heap, lowest sampled largest free block, and sample count. Heap sampling
during writes is included in the stage timing.
