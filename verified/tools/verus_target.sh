#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# This library is free software; you can redistribute it and/or
# modify it under the terms of the GNU Lesser General Public
# License as published by the Free Software Foundation; version
# 2.1 only.
#
# This library is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
# Lesser General Public License for more details.
#
# The license can be found in the file `LICENSE` in the top level
# directory of this repository.

# Builds the Verus installation the gate's proofs run with, for one Rust
# target: a copy of the pinned Verus executables (verified/VERUS-PIN, located
# by verus_pinned.sh; their Z3 linked), next to
# verus_builtin and vstd built here for TARGET from the crates.io sources
# that the crates' Cargo.lock files pin, with vstd's `alloc` feature only.
#
# Why not the release's vstd: the Verus release ships a prebuilt vstd
# (vstd.vir, with `std` and `alloc`, built by the Verus release and not
# verified here) for the host only and loads it from the directory of its
# executable. The crates' own dependency (`cargo verus verify`, the
# section `verus-cargo`) is the crates.io vstd with `alloc` only (Cargo's
# feature resolution for the core: `default-features = false, features =
# ["alloc"]`, the spec without its `std`), verified from source. Every
# Verus invocation of the gate (verified/check.sh sections verus, verus32,
# verus-cargo, verus-gc) thus proves against one vstd: the same sources,
# the same features, verified by the same Verus and Z3
# (docs/sandbox-guarantee.md section 2.1). For 32-bit words the copy also
# gives the crates the target's `usize`: Verus fixes the width of `usize`
# from the crate's `global size_of usize` declaration and checks that
# declaration with a compile-time assertion against the target it compiles
# for.
#
# vstd itself is verified for the target here (its lemmas about `usize` are
# then checked with that width too) unless --no-verify is given.
#
# Usage: verified/tools/verus_target.sh [--no-verify] TARGET OUT-DIR
# Prints the path of the Verus executable to run (with `--target TARGET`)
# on success. The result is cached in OUT-DIR (keyed by the Verus version and
# directory, the vstd version and features, and the target).

set -euo pipefail

VERIFY=1
if [ "${1:-}" = "--no-verify" ]; then
  VERIFY=0
  shift
fi
TARGET="${1:?target}"
OUT="${2:?out dir}"
mkdir -p "$OUT"
OUT="$(cd "$OUT" && pwd)"

log() { echo "$*" >&2; }

# The vstd version of the core's lock file (every crate's lock file pins
# the same one; section verus-cargo verifies with that dependency).
LOCK="$(dirname "${BASH_SOURCE[0]}")/../core/Cargo.lock"
VSTD_VERSION="$(sed -n '/^name = "vstd"$/{n;s/^version = "\(.*\)"$/\1/p}' "$LOCK")"
if [ -z "$VSTD_VERSION" ]; then
  log "no vstd version in $LOCK"
  exit 1
fi
# The features Cargo resolves for vstd when it builds the core (and the
# collector, which needs none of them).
VSTD_FEATURES=(alloc)
# The pinned Verus (never another version on the PATH).
VERUS_DIR="$("$(dirname "${BASH_SOURCE[0]}")/verus_pinned.sh")" || exit 1
VERUS_VERSION="$("$VERUS_DIR/verus" --version 2>/dev/null | sed -n "s/^ *Version: //p")"
PIN_VSTD="$(sed -n "s/^vstd *= *//p" "$(dirname "${BASH_SOURCE[0]}")/../VERUS-PIN")"
for l in "$LOCK" "$(dirname "$LOCK")"/../{spec,gc}/Cargo.lock; do
  v="$(sed -n '/^name = "vstd"$/{n;s/^version = "\(.*\)"$/\1/p}' "$l")"
  if [ "$v" != "$PIN_VSTD" ]; then
    log "$l pins vstd $v, verified/VERUS-PIN says $PIN_VSTD (for Verus $VERUS_VERSION): update both together (verified/README.md, \"The Verus pin\")"
    exit 1
  fi
done
TOOLCHAIN="$(sed -n 's/.*"toolchain": "\([^ "]*\).*/\1/p' "$VERUS_DIR/version.json")"
STAMP="$VERUS_VERSION dir=$VERUS_DIR $VSTD_VERSION features=${VSTD_FEATURES[*]} edition=2021 $TARGET verify=$VERIFY"

if [ -f "$OUT/stamp" ] && [ "$(cat "$OUT/stamp")" = "$STAMP" ] && [ -x "$OUT/verus" ]; then
  echo "$OUT/verus"
  exit 0
fi

find_registry() {
  for d in "${CARGO_HOME:-$HOME/.cargo}"/registry/src/*/; do
    if [ -d "$d/vstd-$VSTD_VERSION" ] && [ -d "$d/verus_builtin-$VSTD_VERSION" ]; then
      echo "$d"
      return
    fi
  done
}
REGISTRY="$(find_registry)"
if [ -z "$REGISTRY" ]; then
  # Fetch the pinned sources through cargo (the core's lock file pins them).
  (cd "$(dirname "${BASH_SOURCE[0]}")/../core" && cargo fetch > /dev/null 2>&1) || true
  REGISTRY="$(find_registry)"
fi
if [ -z "$REGISTRY" ]; then
  log "vstd-$VSTD_VERSION sources not found in the cargo registry"
  exit 1
fi
if ! rustup "+$TOOLCHAIN" target list --installed 2>/dev/null | grep -qx "$TARGET"; then
  log "Rust target $TARGET is not installed for $TOOLCHAIN: rustup +$TOOLCHAIN target add $TARGET"
  exit 1
fi

log "Building a Verus installation for $TARGET in $OUT"
rm -f "$OUT/stamp" "$OUT/libvstd.rlib" "$OUT/vstd.vir"
# The executables are copied (they locate their libraries through their own
# path), the proc macros and the solver are host code and are linked.
cp "$VERUS_DIR/verus" "$VERUS_DIR/rust_verify" "$VERUS_DIR/version.json" "$OUT/"
for f in z3 libverus_builtin_macros.so libverus_state_machines_macros.so; do
  ln -sf "$VERUS_DIR/$f" "$OUT/$f"
done
[ -e "$VERUS_DIR/cvc5" ] && ln -sf "$VERUS_DIR/cvc5" "$OUT/cvc5"

# verus_builtin: as Verus' own build compiles it (ghost items kept).
RUSTC_BOOTSTRAP=1 rustc "+$TOOLCHAIN" --edition 2018 --crate-type rlib --crate-name verus_builtin \
  --cfg verus_keep_ghost --target "$TARGET" -O \
  "$REGISTRY/verus_builtin-$VSTD_VERSION/src/lib.rs" -o "$OUT/libverus_builtin.rlib" >&2

VERIFY_ARGS=()
if [ "$VERIFY" = 0 ]; then VERIFY_ARGS+=(--no-verify); fi
# vstd as Cargo compiles it for the crates (its Cargo.toml: edition 2021;
# Verus' release builds its own with 2018), with the copy of Verus (the
# installed one would also find its own host libraries).
FEATURE_ARGS=()
for f in "${VSTD_FEATURES[@]}"; do FEATURE_ARGS+=(--cfg "feature=\"$f\""); done
(cd "$REGISTRY/vstd-$VSTD_VERSION" && \
  RUST_MIN_STACK=$((10 * 1024 * 1024)) "$OUT/verus" --is-vstd --crate-type=lib --crate-name vstd \
    --edition=2021 --target "$TARGET" -L "$OUT" \
    --extern verus_builtin="$OUT/libverus_builtin.rlib" \
    --extern verus_builtin_macros="$VERUS_DIR/libverus_builtin_macros.so" \
    --extern verus_state_machines_macros="$VERUS_DIR/libverus_state_machines_macros.so" \
    "${FEATURE_ARGS[@]}" \
    "${VERIFY_ARGS[@]}" --export "$OUT/vstd.vir" --compile -o "$OUT/libvstd.rlib" \
    vstd.rs) > "$OUT/vstd.log" 2>&1 || {
  tail -40 "$OUT/vstd.log" >&2
  log "building vstd for $TARGET failed (log: $OUT/vstd.log)"
  exit 1
}
grep -E '^verification results' "$OUT/vstd.log" >&2 || true
echo "$STAMP" > "$OUT/stamp"
echo "$OUT/verus"
