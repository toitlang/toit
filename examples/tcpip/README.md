# ESP32 SoftAP TCP benchmark

Use two ESP32s. Keep the peer on the stock lwIP firmware and run the station
first on stock lwIP and then on the Toit TCP/IP firmware. Keep the boards in
the same positions and use the same test network and channel for both runs.
The benchmark runs on an isolated Wi-Fi network and needs no internet access.
For a faster peer on a shared LAN, see the [Linux peer benchmark](linux-peer.md).

To measure the TCP code independently of radio conditions, run
`build/host/sdk/bin/toit run -O2 examples/tcpip/bench-virtual.toit` on the host.
This runs both endpoints in the same VM over a virtual Ethernet link. Each
of five rounds transfers 4 MiB each way and verifies 50 single-byte echoes.
The host run uses direct sockets. It excludes the Wi-Fi driver and service
RPC costs. Use the transfer rates for comparisons between revisions on
the same host. The free-memory fields apply only to embedded devices.

## Build and run

Build both envelopes from the repository root with `make esp32 esp32-tcpip`.
The default envelopes for a classic ESP32 are `build/esp32/firmware.envelope`
and `build/esp32-tcpip/firmware.envelope`. Use the host SDK that was built with
these envelopes. The peer uses channel 6 and the stock SoftAP IPv4 address
`200.200.200.1` on TCP port 7799.

Create a temporary working directory and put a `wifi.json` file there with
the two string fields below. Fill them with your test SSID and an 8–63 byte
test password. Both boards use this asset. Keep the temporary directory
private because the asset and resulting envelopes contain the credentials.

```json
{
  "TEST_SSID": "",
  "TEST_PASSWORD": ""
}
```

Run these commands from the repository root. Set `BENCH_DIR` to the directory
containing `wifi.json`.

```sh
TOIT=build/host/sdk/bin/toit
"$TOIT" tool assets -e "$BENCH_DIR/wifi.assets" create
"$TOIT" tool assets -e "$BENCH_DIR/wifi.assets" add --format=tison wifi "$BENCH_DIR/wifi.json"

for role in peer station; do
  "$TOIT" compile -O2 --snapshot -o "$BENCH_DIR/$role.snapshot" \
    "examples/tcpip/softap-bench-$role.toit"
done

"$TOIT" tool firmware -e build/esp32/firmware.envelope container install \
  --assets="$BENCH_DIR/wifi.assets" -o "$BENCH_DIR/peer.envelope" \
  bench-peer "$BENCH_DIR/peer.snapshot"
"$TOIT" tool firmware -e build/esp32/firmware.envelope container install \
  --assets="$BENCH_DIR/wifi.assets" -o "$BENCH_DIR/station-lwip.envelope" \
  bench-station "$BENCH_DIR/station.snapshot"
"$TOIT" tool firmware -e build/esp32-tcpip/firmware.envelope container install \
  --assets="$BENCH_DIR/wifi.assets" -o "$BENCH_DIR/station-toit.envelope" \
  bench-station "$BENCH_DIR/station.snapshot"
```

Set `PEER_PORT` and `STATION_PORT` to the serial ports of the two boards.
Flash the peer and wait for `SOFTAP_PEER_READY` on its serial console. Flash
the lwIP station and save its serial output through `SOFTAP_DONE`. Then
flash the Toit TCP/IP station and capture the same output. Reset the peer
between runs to start its round counter and heap measurements from boot.

```sh
"$TOIT" tool firmware -e "$BENCH_DIR/peer.envelope" flash --port="$PEER_PORT"
"$TOIT" tool firmware -e "$BENCH_DIR/station-lwip.envelope" flash --port="$STATION_PORT"
"$TOIT" tool firmware -e "$BENCH_DIR/station-toit.envelope" flash --port="$STATION_PORT"
```

## Measurements

Each of the five rounds opens a fresh TCP connection and streams 256 KiB in
each direction, download first. Each sender reuses a 1024-byte external
buffer. Both receivers verify the length and Adler-32 checksum. The upload
timer runs through the peer's acknowledgment of the verified payload. The
download timer starts with the station's request and ends with checksum
verification. The station then sends 50 individual bytes and checks each
echo before sending the next. Both sockets use TCP_NODELAY.

`SOFTAP_ROUND` reports each round's rates in decimal kbit/s and mean echo
round-trip time in microseconds. `SOFTAP_DONE` reports the five-round
medians. Compare the station's `SOFTAP_HEAP` lines for the lowest observed
free system heap, lowest observed largest free block, and number of samples
during download, upload and echo. Both boards sample after each read and
write using a preallocated statistics list. The timing includes sampling.
`SOFTAP_IDLE` lines report heap after a requested collection at idle points.
Automatic collections can occur during transfers.

For simultaneous station, SoftAP and ESP-NOW testing, see the
[two-board Wi-Fi regression test](dual-wifi.md).

To measure the effect of allocating application memory during a single
TCP transfer, see the [memory pressure benchmark](pressure.md).
