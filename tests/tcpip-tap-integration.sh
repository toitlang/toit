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
  for log in "$log_directory/server.log" "$log_directory/ipv6-server.log"; do
    if [ -f "$log" ]; then cat "$log"; fi
  done
  if [ "$test_status" -eq 0 ] && [ "${TCPIP_KEEP_ARTIFACTS:-0}" -eq 0 ]; then
    rm -rf -- "$log_directory"
  else
    printf 'TAP artifacts at %s\n' "$log_directory" >&2
  fi
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

wait_for_server() {
  attempt=0
  while ! grep -q "^$1\$" "$2"; do
    kill -0 "$server_pid" 2>/dev/null || return 1
    attempt=$((attempt + 1))
    if [ "$attempt" -ge 500 ]; then
      echo "Timed out waiting for $1." >&2
      return 1
    fi
    sleep 0.02
  done
}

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

wait_for_server TCPIP_CONFORMANCE_TAP_READY "$log_directory/server.log"

timeout 50 "$log_directory/conformance-peer" "$interface" "$corpus" \
    --pcap "$log_directory/conformance.pcap"
wait "$server_pid"
server_pid=
grep -q '^TCPIP_CONFORMANCE_TAP_PASS$' "$log_directory/server.log"

ipv6_interface=toit-tap-v6
ipv6_address=fd42:746f:6974:1::2
tcp_port=8080
udp_port=9000
ip tuntap add dev "$ipv6_interface" mode tap
sysctl -qw "net.ipv6.conf.$ipv6_interface.disable_ipv6=0"
ip link set dev "$ipv6_interface" address 02:00:00:00:00:01 mtu 1280 up
ip -6 addr add fd42:746f:6974:1::1/64 dev "$ipv6_interface" nodad

setsid "$toit" run -O "$optimization" "$test_dir/tcpip-ipv6-tap-server.toit" \
    "$ipv6_interface" "$ipv6_address" "$tcp_port" "$udp_port" >"$log_directory/ipv6-server.log" 2>&1 &
server_pid=$!
wait_for_server TCPIP_IPV6_TAP_READY "$log_directory/ipv6-server.log"

ipv6_stat() {
  awk -v key="$1" '$1 == key { print $2; found = 1 } END { if (!found) exit 1 }' /proc/net/snmp6
}

ping -6 -n -c 1 -W 3 "$ipv6_address"
sent_fragments=$(ipv6_stat Ip6FragCreates)
reassemblies=$(ipv6_stat Ip6ReasmOKs)
# A 1400-byte echo payload exceeds the 1280-byte MTU in both directions.
ping -6 -n -c 1 -W 3 -M dont -s 1400 "$ipv6_address"
if [ "$(ipv6_stat Ip6FragCreates)" -le "$sent_fragments" ] ||
    [ "$(ipv6_stat Ip6ReasmOKs)" -le "$reassemblies" ]; then
  echo "Linux did not fragment the IPv6 echo request and reassemble its reply." >&2
  exit 1
fi

timeout 10 python3 - "$ipv6_address" "$tcp_port" "$udp_port" <<'PYTHON'
import socket
import sys

address = sys.argv[1]
tcp_port, udp_port = map(int, sys.argv[2:])

with socket.socket(socket.AF_INET6, socket.SOCK_DGRAM) as udp:
    udp.settimeout(3)
    udp.connect((address, udp_port))
    payload = b"Linux IPv6 UDP over TAP"
    udp.send(payload)
    if udp.recv(1024) != payload:
        raise RuntimeError("IPv6 UDP echo did not match")

    with socket.socket(socket.AF_INET6, socket.SOCK_STREAM) as tcp:
        tcp.settimeout(3)
        tcp.connect((address, tcp_port))
        payload = bytes(range(256)) * 16
        tcp.sendall(payload)
        tcp.shutdown(socket.SHUT_WR)
        response = bytearray()
        for chunk in iter(lambda: tcp.recv(4096), b""):
            response.extend(chunk)
        if response != payload:
            raise RuntimeError("IPv6 TCP echo did not match")

    udp.send(b"complete")
PYTHON

wait "$server_pid"
server_pid=
grep -q '^TCPIP_IPV6_TAP_PASS$' "$log_directory/ipv6-server.log"
NAMESPACE
