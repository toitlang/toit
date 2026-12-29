#!/bin/bash
# Copyright (C) 2026 Toit contributors.
# Extra flash-only variants with shared public CAs. Use the same binary VM.
set -eo pipefail
toit=../build/host/sdk/bin/toit
for bundle in common all; do
  sed -e '/^import tls$/a import certificate-roots' \
      -e "/cert.DER/a\  certificate-roots.install-$bundle-trusted-roots" native.toit > "$bundle.toit"
  for role in local provider; do
    from=native-local
    if [[ $role = provider ]]; then from=provider-native; fi
    name=$bundle-$role
    sed -e "s/import .native as engine/import .$bundle as engine/" "$from.toit" > "$name.toit"
    "$toit" compile -s -O2 -o "out/$name.snapshot" "$name.toit"
    "$toit" tool firmware -e out/y/firmware.envelope container install -o "out/$name.envelope" "$role" "out/$name.snapshot"
    "$toit" tool firmware -e "out/$name.envelope" extract --format binary -o "out/$name.app"
  done
done
# Compile with the compact Web PKI anchor list included explicitly.
sed 's/--trust-roots=\[root\]/--trust-roots=(tls13.WEB-PKI-TRUST-ANCHORS + [root])/' toit.toit > web.toit
for role in local provider; do
  from=toit-local
  if [[ $role = provider ]]; then from=provider-toit; fi
  name=web-$role
  sed 's/import .toit as engine/import .web as engine/' "$from.toit" > "$name.toit"
  "$toit" compile -s -O2 -o "out/$name.snapshot" "$name.toit"
  "$toit" tool firmware -e out/n/firmware.envelope container install -o "out/$name.envelope" "$role" "out/$name.snapshot"
  "$toit" tool firmware -e "out/$name.envelope" extract --format binary -o "out/$name.app"
done
python3 - <<'PY'
from flash import header,Path
for name in ['common','all','web']:
    for role in ['local','provider']:
        print(name,role,header(Path(f"out/{name}-{role}.app")))
PY
