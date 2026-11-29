#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# The 32-bit renderings in the device configuration (README, "The device
# configuration"): copies SRC (a tree of 32-bit renderings with the
# hand-written headers next to them: $GEN32, or a mutant's copy) to DST and
# writes the devices' values of device-constants.txt into the copy:
#   `NAME VALUE` and `ghost NAME VALUE`: the `#define NAME ...` line of
#     model/constants.h becomes `#define NAME VALUE`;
#   `type NAME HEADER TYPE...`: the `typedef ... NAME;` line of HEADER
#     (relative to this directory) becomes `typedef TYPE... NAME;`.
# Each must replace exactly one line (a renamed constant or typedef fails
# here, not as a proof that silently used the host's value).
# run.sh's device_entries and mutant.sh's device variant (MUTANT_DEVICE=1)
# verify renderings in such a copy; device-check.sh checks every value
# against each device's compile command.
#
# Usage: device-model.sh SRC DST

set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
src="$1"; dst="$2"
rm -rf "$dst"
cp -r "$src" "$dst" || exit 1
while read -r line; do
  case "$line" in ''|'#'*) continue ;; esac
  set -- $line
  if [ "$1" = type ]; then
    name="$2" header="$3"
    shift 3
    NAME="$name" TYPE="$*" perl -0pi -e '$n = s/^typedef [^;\n]* \Q$ENV{NAME}\E;$/typedef $ENV{TYPE} $ENV{NAME};/mg; END { exit($n == 1 ? 0 : 1) }' \
      "$dst/$header" || { printf 'FAIL  %-40s no single typedef of %s in %s\n' device-constants "$name" "$header"; exit 1; }
    continue
  fi
  [ "$1" = ghost ] && shift
  NAME="$1" VALUE="$2" perl -0pi -e '$n = s/^#define \Q$ENV{NAME}\E .*$/#define $ENV{NAME} $ENV{VALUE}/mg; END { exit($n == 1 ? 0 : 1) }' \
    "$dst/model/constants.h" || { printf 'FAIL  %-40s no single #define %s in model/constants.h\n' device-constants "$1"; exit 1; }
done < "$here/device-constants.txt"
