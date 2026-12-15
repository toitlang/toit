# Simultaneous Wi-Fi station, SoftAP and ESP-NOW test

Use two ESP32s running the Toit TCP/IP firmware. Board A opens a SoftAP on
channel 6. Board B joins it as a station and starts its own SoftAP on the same
channel. B then signals A over UDP port 9001 to join the second network.
Both SoftAPs listen on the same IPv4 address and UDP and TCP port,
`200.200.200.1:9001`. Each station contacts the other board's SoftAP and
checks the board and interface identity in its replies. Both stations also
bind their UDP sockets to port 9001.

Before joining B, A scans channel 6 while serving B. With all four Wi-Fi
interfaces up, both boards check that a conflicting ESP-NOW channel is
rejected. A uses channel 0 to follow Wi-Fi and B explicitly selects channel 6.
The boards exchange unencrypted ESP-NOW broadcasts, then send UDP and
256 KiB of checksum-verified TCP data over each link while ESP-NOW is open.
`SOFTAP_HEAP` reports the minimum sampled free memory during each transfer.
B then closes its SoftAP and the boards check that A's SoftAP and B's
station still exchange UDP and TCP traffic. A closes its station and the
boards check the original connection again.

## Build

From the repository root, build the matching host SDK and ESP32 firmware
envelope with `make esp32-tcpip`. The commands below use the default paths
for classic ESP32. For other chips, set `BASE_ENVELOPE` to the corresponding
Toit TCP/IP envelope. Use a private working directory for the temporary
configuration and firmware that contains it.

```sh
TOIT=build/host/sdk/bin/toit
BASE_ENVELOPE=build/esp32-tcpip/firmware.envelope
DUAL_DIR=$(mktemp -d)
python3 - "$DUAL_DIR/wifi.json" <<'PY'
import json
import secrets
import sys

config = {}
for board in ("A", "B"):
    config[f"{board}_SSID"] = f"dual-{board.lower()}-{secrets.token_hex(6)}"
    config[f"{board}_PASSWORD"] = secrets.token_hex(12)
with open(sys.argv[1], "w") as stream:
    json.dump(config, stream)
PY

"$TOIT" tool assets -e "$DUAL_DIR/wifi.assets" create
"$TOIT" tool assets -e "$DUAL_DIR/wifi.assets" add --format=tison wifi "$DUAL_DIR/wifi.json"
for board in a b; do
  "$TOIT" compile -O2 --snapshot -o "$DUAL_DIR/dual-$board.snapshot" \
    "examples/tcpip/dual-wifi-$board.toit"
  "$TOIT" tool firmware -e "$BASE_ENVELOPE" container install \
    --assets="$DUAL_DIR/wifi.assets" -o "$DUAL_DIR/dual-$board.envelope" \
    "dual-$board" "$DUAL_DIR/dual-$board.snapshot"
done
```

## Run

Set `A_PORT` and `B_PORT` to the boards' serial ports. Flash A first,
wait for `DUAL_AP_READY side=A` on its serial console, then flash B.
Restart both boards in the same order if you want to run the test again.

```sh
"$TOIT" tool firmware -e "$DUAL_DIR/dual-a.envelope" flash --port="$A_PORT"
"$TOIT" tool firmware -e "$DUAL_DIR/dual-b.envelope" flash --port="$B_PORT"
```

Both consoles report `DUAL_BOTH_WIFI_OK`, `DUAL_ESPNOW_OK`, and
`DUAL_ORIGINAL_LINK_OK` after each of the two interface closures. The test
passes when both boards reach `DUAL_DONE`. On failure the board prints
`DUAL_FAIL`. The containers sleep for three minutes after reporting the result.
