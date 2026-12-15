#!/bin/sh
# Copyright (C) 2026 Toit contributors.
# Use of this source code is governed by a Zero-Clause BSD license that can
# be found in the tests/LICENSE file.

set -eu
export LC_ALL=C

test_dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
toit=${1:-"$test_dir/../build/host/sdk/bin/toit"}
optimization=${2:-1}

case "$#" in 0|1|2) ;; *) echo "Usage: $0 [TOIT [OPTIMIZATION_LEVEL]]" >&2; exit 2 ;; esac
case "$optimization" in 1|2) ;; *) echo "Optimization level must be 1 or 2." >&2; exit 2 ;; esac
case "${TCPIP_KEEP_ARTIFACTS:-0}" in 0|1) ;; *) echo "TCPIP_KEEP_ARTIFACTS must be 0 or 1." >&2; exit 2 ;; esac

exec unshare --user --map-root-user --net sh -s -- "$test_dir" "$toit" "$optimization" <<'NAMESPACE'
set -eu
test_dir=$1
toit=$2
optimization=$3
interface=toit-tap-test
corpus=$test_dir/conformance/tcp-rfc9293-v1.json
log_directory=$(mktemp -d)
server_pid=

cleanup() {
  test_status=$?
  if [ -n "$server_pid" ]; then
    /bin/kill -TERM -- "-$server_pid" 2>/dev/null || kill "$server_pid" 2>/dev/null || true
    wait "$server_pid" 2>/dev/null || true
  fi
  if [ -f "$log_directory/server.log" ]; then
    cat "$log_directory/server.log"
  fi
  if [ "$test_status" -eq 0 ] && [ "${TCPIP_KEEP_ARTIFACTS:-0}" -eq 0 ]; then
    rm -rf -- "$log_directory"
  else
    printf 'TAP artifacts at %s\n' "$log_directory" >&2
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

"${CXX:-c++}" -std=c++11 -O2 -Wall -Wextra -Werror \
    "$test_dir/tcpip-conformance-peer.cc" -o "$log_directory/conformance-peer"
"$log_directory/conformance-peer" --self-test \
    "$corpus" "$test_dir/conformance/tcp-invalid-v1.json"

ip tuntap add dev "$interface" mode tap
if [ -e "/proc/sys/net/ipv6/conf/$interface/disable_ipv6" ]; then
  sysctl -qw "net.ipv6.conf.$interface.disable_ipv6=1"
fi
ip link set dev "$interface" mtu 1500 up

setsid "$toit" run -O "$optimization" "$test_dir/tcpip-conformance-tap-server.toit" \
    "$interface" "$corpus" >"$log_directory/server.log" 2>&1 &
server_pid=$!

attempt=0
while ! grep -q '^TCPIP_CONFORMANCE_TAP_READY$' "$log_directory/server.log"; do
  kill -0 "$server_pid" 2>/dev/null || exit 1
  attempt=$((attempt + 1))
  if [ "$attempt" -ge 500 ]; then
    echo "Timed out waiting for the TAP server." >&2
    exit 1
  fi
  sleep 0.02
done

timeout 50 "$log_directory/conformance-peer" "$interface" "$corpus" \
    --pcap "$log_directory/conformance.pcap"
wait "$server_pid"
server_pid=
grep -q '^TCPIP_CONFORMANCE_TAP_PASS$' "$log_directory/server.log"
NAMESPACE
