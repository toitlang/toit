#!/bin/bash
# Copyright (C) 2026 Toit contributors.
# Run from the benchmark's bench directory in an isolated TCP/IP checkout.
set -euo pipefail
mkdir -p out
cp package.lock.in package.lock
for template in *.toit.in; do cp "$template" "${template%.in}"; done
fetch_package() {
  local name=$1 repo=$2 revision=$3
  git init -q "out/$name"
  git -C "out/$name" fetch -q --depth=1 "$repo" "$revision"
  git -C "out/$name" checkout --detach "$revision"
}
fetch_package http https://github.com/toitlang/pkg-http.git 52ea9c563fd9fb4c5224937bebfcc1e926355452
fetch_package tls13 https://github.com/close2/toit-tls13.git 53f5c9d687530d2cda06377cc80d04f9a707df87
fetch_package roots "${ROOTS_REPO:-https://github.com/toitware/toit-cert-roots.git}" 438e64b3c836140b12513c914415c9205ca56eb2
# The experimental TCP branch adds two required methods to tcp.Socket.
sed -i '/^  no-delay ->/i\  keep-alive -> bool: return raw-socket_.keep-alive\n  keep-alive= value/bool: raw-socket_.keep-alive = value\n' out/tls13/src/socket.toit
python3 cert.py
