#!/bin/bash
# Copyright (C) 2026 Toit contributors.
set -eo pipefail
toit=../build/host/sdk/bin/toit
build_snapshot() {
  "$toit" compile -s -O2 -o "out/$1.snapshot" "$1.toit"
}
install_image() {
  "$toit" tool firmware -e "out/$1.envelope" container install --trigger="$5" -o "out/$2.envelope" "$3" "out/$4.snapshot"
}
for engine in "$@"; do
  mode=y
  port=36250
  if [[ $engine = toit ]]; then mode=n; port=36253; fi
  build_snapshot provider-$engine
  for style in local remote dynamic; do
    name=$engine-$style
    if [[ $style = local ]]; then
      imports="import .$engine as engine"
      connect='engine.connect socket server-name'
    else
      imports="import .$style as rpc\\nimport .record-$engine as engine"
      connect='engine.attach socket server-name (rpc.connect socket server-name)'
    fi
    port=$((port + 1))
    sed -e "s|36231|$port|" -e "s|^IMPORTS|$imports|" -e "s|CONNECT|$connect|" app.template > "$name.toit"
    build_snapshot "$name"
    base=$mode/firmware
    if [[ $style != local ]]; then
      trigger=boot
      if [[ $style = dynamic ]]; then trigger=none; fi
      install_image "$base" "$name-provider" handshaker provider-$engine "$trigger"
      base="$name-provider"
    fi
    install_image "$base" "$name" app "$name" boot
    "$toit" tool firmware -e "out/$name.envelope" extract --format image -o "out/$name.bin"
    "$toit" tool firmware -e "out/$name.envelope" extract --format binary -o "out/$name.app"
  done
done
