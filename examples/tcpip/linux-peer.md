# ESP32 TCP benchmark with a Linux peer

Run the peer on Linux and flash the same benchmark snapshot onto the same
ESP32 with each firmware. Keep the peer, access point, channel, and ESP32
position fixed across runs.

## Connect the ESP32 and Linux host

On an existing LAN, connect Linux by Ethernet to the LAN that serves the
ESP32's 2.4 GHz Wi-Fi. An access point with client isolation enabled may
prevent the ESP32 from reaching Linux. Use the Linux LAN IPv4 address shown
by `ip -brief -4 address` as `PEER_IPV4`. The ESP32 must be able to reach
TCP port 7799 on that address.

For a direct Wi-Fi link, use an AP-capable Linux Wi-Fi adapter managed by
NetworkManager. Set `AP_IF` to that interface and `TEST_SSID` to the new
hotspot's SSID. This example uses a fixed 2.4 GHz channel. The hotspot
provides DHCP, and the benchmark works without an internet uplink.

```sh
nmcli device wifi hotspot ifname "$AP_IF" con-name toit-tcp-bench \
  ssid "$TEST_SSID" band bg channel 6
nmcli -g IP4.ADDRESS device show "$AP_IF"
nmcli --show-secrets -g 802-11-wireless-security.psk connection show toit-tcp-bench
```

Use the hotspot IPv4 address without the prefix length and put the generated
WPA password in the asset below. After both runs, stop the hotspot with
`nmcli connection down toit-tcp-bench`.

## Build and run

Run `make esp32 esp32-tcpip` from the repository root to build the classic
ESP32 envelopes. Use the host SDK built with those envelopes. Save this JSON
as `wifi.json` in a private temporary directory and set `BENCH_DIR` to that
directory. Replace the three placeholders with the values for your network.

```json
{
  "TEST_SSID": "test-network",
  "TEST_PASSWORD": "test-password",
  "PEER_IPV4": "192.0.2.1",
  "LARGE_TRANSFER": false,
  "EXTENDED": false
}
```

The default transfers 256 KiB in each direction per round. Set `LARGE_TRANSFER`
to `true` to use 4 MiB for all five rounds. Set `EXTENDED` to `true` to run five
standard rounds, one timed 4 MiB round, and three separate 256 KiB rounds for
heap sampling. Select at most one option and use the same asset for both
firmwares.

```sh
TOIT=build/host/sdk/bin/toit
"$TOIT" tool assets -e "$BENCH_DIR/wifi.assets" create
"$TOIT" tool assets -e "$BENCH_DIR/wifi.assets" add --format=tison wifi "$BENCH_DIR/wifi.json"
"$TOIT" compile -O2 --snapshot -o "$BENCH_DIR/station.snapshot" examples/tcpip/bench-device.toit

for firmware in esp32 esp32-tcpip; do
  "$TOIT" tool firmware -e "build/$firmware/firmware.envelope" container install \
    --assets="$BENCH_DIR/wifi.assets" -o "$BENCH_DIR/$firmware.envelope" \
    bench-station "$BENCH_DIR/station.snapshot"
done

"$TOIT" run examples/tcpip/bench-peer.toit
```

Leave the peer running after `BENCH_PEER_LISTENING` and use a second terminal
with the same `TOIT` and `BENCH_DIR` values. Set `STATION_PORT` to the
ESP32's serial port. Run each command separately and capture its output
through `BENCH_DONE` before moving to the next firmware.

```sh
"$TOIT" tool firmware -e "$BENCH_DIR/esp32.envelope" flash --port="$STATION_PORT"
"$TOIT" tool firmware -e "$BENCH_DIR/esp32-tcpip.envelope" flash --port="$STATION_PORT"
```

## Read the results

Each round uses a fresh TCP connection and sends the download
before the upload over TCP_NODELAY. Both receivers verify the payload length
and Adler-32 checksum. The download timer ends after device verification.
The upload timer ends when the Linux peer acknowledges its verified payload.
Each round verifies 50 single-byte echoes. The timed rounds report their mean
round-trip time.

Use `BENCH_ROUND` for individual results and `BENCH_SUMMARY` for medians.
Throughput is in decimal kbit/s. RTT is in microseconds. `BENCH_ROUND` also
reports the ESP32's free system heap and largest free block after its
connection closes. Five `BENCH_PEER_DONE` lines and the device's `BENCH_DONE`
mark a successful default or large run.

Extended runs produce nine `BENCH_PEER_DONE` lines. `BENCH_RADIO` reports the
ESP32's Wi-Fi channel and RSSI. `BENCH_LARGE_DOWN`, `BENCH_LARGE_UP`, and
`BENCH_LARGE_RTT` report the throughput and mean echo RTT for the additional
4 MiB round. `BENCH_SUMMARY` covers the five standard rounds.

`SOFTAP_HEAP` reports minimum free system heap and minimum largest free block
during downloads and uploads across the three sampling rounds. The samples
are taken after each payload read or write. `SOFTAP_IDLE` reports heap after
garbage collection before the first sampling connection and after the last
one closes, with Wi-Fi still connected at both points.

For a Linux loopback smoke test, leave the peer listening and run the
device program locally with a peer address. Add the trailing `large`
argument to use 4 MiB for all five rounds, or `extended` for the additional
timed round and heap sampling rounds. Ignore the heap fields on Linux.
The host VM returns the maximum small integer for both system heap counters.

```sh
"$TOIT" run examples/tcpip/bench-device.toit 127.0.0.1
"$TOIT" run examples/tcpip/bench-device.toit 127.0.0.1 large
"$TOIT" run examples/tcpip/bench-device.toit 127.0.0.1 extended
```
