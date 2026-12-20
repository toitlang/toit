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

# Locates the Verus release pinned by verified/VERUS-PIN and prints the
# directory of its executables (verus, cargo-verus, rust_verify, z3). Every
# use of Verus in the repository goes through this script; a `verus` of
# another version is never used.
#
# The directory is, in this order:
#   1. $TOIT_VERUS_DIR, if set. Its `verus --version` must be the pin's,
#      else the script fails (it never falls back silently).
#   2. The directory of the `verus` on the PATH (symbolic links resolved),
#      if its version is the pin's.
#   3. The cache $TOIT_VERUS_CACHE/VERSION (default
#      ${XDG_CACHE_HOME:-$HOME/.cache}/toit-sandbox/verus/VERSION), shared
#      by all worktrees. When it is missing it is filled once, under a lock,
#      from the first available release archive: $TOIT_VERUS_ARCHIVE; the
#      AUR package's download (${XDG_CACHE_HOME:-$HOME/.cache}/yay/
#      verus-bin/ARCHIVE); a download of the pin's URL (the release asset
#      on github.com/verus-lang/verus) unless TOIT_VERUS_OFFLINE=1. The
#      archive's SHA-256 is checked against the pin before it is unpacked;
#      it is unpacked beside the cache entry and renamed into place.
# The Rust toolchain of the pin must be installed (rustup).
#
# Usage: verified/tools/verus_pinned.sh                print the directory
#        verified/tools/verus_pinned.sh --version      print the pinned version
#        verified/tools/verus_pinned.sh --run CMD ARG...
#                         run CMD with the directory first on the PATH (and
#                         VERUS_Z3_PATH its z3)
#        verified/tools/verus_pinned.sh --self-test
# Environment: TOIT_VERUS_DIR, TOIT_VERUS_CACHE, TOIT_VERUS_ARCHIVE,
# TOIT_VERUS_OFFLINE (above); TOIT_VERUS_PIN, another pin file (the
# self-test's).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN_FILE="$(realpath -m "${TOIT_VERUS_PIN:-$HERE/../VERUS-PIN}")"
SELF="$HERE/verus_pinned.sh"

log() { echo "verus_pinned.sh: $*" >&2; }
die() { log "$*"; exit 1; }

pin_value() {  # KEY
  sed -n "s/^$1 *= *\\(.*[^ ]\\) *\$/\\1/p" "$PIN_FILE" | head -1
}

load_pin() {
  [ -f "$PIN_FILE" ] || die "no pin file $PIN_FILE"
  PIN_VERSION="$(pin_value version)"
  PIN_ARCHIVE="$(pin_value archive)"
  PIN_SHA256="$(pin_value sha256)"
  PIN_URL="$(pin_value url)"
  PIN_DIRECTORY="$(pin_value directory)"
  PIN_TOOLCHAIN="$(pin_value toolchain)"
  local k
  for k in PIN_VERSION PIN_ARCHIVE PIN_SHA256 PIN_URL PIN_DIRECTORY PIN_TOOLCHAIN; do
    [ -n "${!k}" ] || die "$PIN_FILE: no ${k#PIN_} (key = value)"
  done
  case "$PIN_SHA256" in
    *[!0-9a-f]*) die "$PIN_FILE: sha256 is not 64 lower-case hex digits" ;;
  esac
  [ ${#PIN_SHA256} = 64 ] || die "$PIN_FILE: sha256 is not 64 lower-case hex digits"
}

# The version DIR/verus reports ("" if none).
version_of() {
  [ -x "$1/verus" ] || return 0
  { "$1/verus" --version 2> /dev/null || true; } | sed -n "s/^ *Version: *//p" | head -1
}

# The files of a release directory that the repository uses.
complete() {
  local f
  for f in verus rust_verify cargo-verus z3 version.json libverus_builtin_macros.so libverus_state_machines_macros.so; do
    [ -e "$1/$f" ] || return 1
  done
}

check_toolchain() {
  if command -v rustup > /dev/null \
      && ! rustup toolchain list 2> /dev/null | sed 's/ .*//' | grep -qxF "$PIN_TOOLCHAIN"; then
    die "Verus $PIN_VERSION needs the Rust toolchain $PIN_TOOLCHAIN: rustup toolchain install ${PIN_TOOLCHAIN%%-*}"
  fi
}

CACHE_ROOT="${TOIT_VERUS_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/toit-sandbox/verus}"
YAY_ARCHIVE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/yay/verus-bin"

# What `verus` on the PATH is, for messages.
path_description() {
  local v
  v="$(command -v verus 2> /dev/null || true)"
  if [ -z "$v" ]; then
    echo "no verus on the PATH"
  else
    echo "$v on the PATH is version $(version_of "$(dirname "$(readlink -f "$v")")" | sed 's/^$/(unknown)/')"
  fi
}

how_to_provide() {
  cat >&2 << EOF
  Verus $PIN_VERSION is pinned by $PIN_FILE; $(path_description).
  Provide it in one of these ways:
    - TOIT_VERUS_ARCHIVE=/path/to/$PIN_ARCHIVE (sha256 $PIN_SHA256),
      downloaded from $PIN_URL;
    - allow the download (unset TOIT_VERUS_OFFLINE);
    - TOIT_VERUS_DIR=DIR, the unpacked release (DIR/verus --version: $PIN_VERSION).
  The release is unpacked into $CACHE_ROOT/$PIN_VERSION.
EOF
}

sha_of() { sha256sum "$1" | cut -d' ' -f1; }

# Fills CACHE_ROOT/PIN_VERSION; the caller holds the lock.
fill_cache() {
  local target="$CACHE_ROOT/$PIN_VERSION" archive="" tmp="" sha
  tmp="$(mktemp -d "$CACHE_ROOT/.fill-$PIN_VERSION.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  if [ -n "${TOIT_VERUS_ARCHIVE:-}" ]; then
    [ -f "$TOIT_VERUS_ARCHIVE" ] || die "TOIT_VERUS_ARCHIVE names no file: $TOIT_VERUS_ARCHIVE"
    archive="$TOIT_VERUS_ARCHIVE"
  elif [ -f "$YAY_ARCHIVE_DIR/$PIN_ARCHIVE" ] && [ "$(sha_of "$YAY_ARCHIVE_DIR/$PIN_ARCHIVE")" = "$PIN_SHA256" ]; then
    archive="$YAY_ARCHIVE_DIR/$PIN_ARCHIVE"
  elif [ "${TOIT_VERUS_OFFLINE:-0}" != 1 ]; then
    log "downloading $PIN_URL"
    if command -v curl > /dev/null; then
      curl -fL --retry 3 -sS -o "$tmp/$PIN_ARCHIVE" "$PIN_URL" || { how_to_provide; die "the download of $PIN_URL failed"; }
    elif command -v wget > /dev/null; then
      wget -q -O "$tmp/$PIN_ARCHIVE" "$PIN_URL" || { how_to_provide; die "the download of $PIN_URL failed"; }
    else
      how_to_provide; die "neither curl nor wget for the download"
    fi
    archive="$tmp/$PIN_ARCHIVE"
  else
    how_to_provide
    die "Verus $PIN_VERSION not found: no archive (TOIT_VERUS_ARCHIVE, $YAY_ARCHIVE_DIR/$PIN_ARCHIVE) and TOIT_VERUS_OFFLINE=1"
  fi
  sha="$(sha_of "$archive")"
  if [ "$sha" != "$PIN_SHA256" ]; then
    how_to_provide
    die "SHA-256 mismatch: $archive is $sha, the pin says $PIN_SHA256; not unpacked"
  fi
  log "unpacking $archive into $target"
  mkdir "$tmp/unpack"
  if command -v unzip > /dev/null; then
    unzip -q "$archive" -d "$tmp/unpack" || die "unzip $archive failed"
  elif command -v bsdtar > /dev/null; then
    bsdtar -xf "$archive" -C "$tmp/unpack" || die "bsdtar -xf $archive failed"
  else
    die "neither unzip nor bsdtar to unpack $archive"
  fi
  local dir="$tmp/unpack/$PIN_DIRECTORY"
  complete "$dir" || die "$archive has no complete $PIN_DIRECTORY/ (verus, rust_verify, cargo-verus, z3, ...)"
  local v
  v="$(version_of "$dir")"
  [ "$v" = "$PIN_VERSION" ] || die "the verus in $archive reports version '$v', the pin says $PIN_VERSION"
  mv -T "$dir" "$target"
  rm -rf "$tmp"
  trap - EXIT
}

locate() {
  load_pin
  local d v
  if [ -n "${TOIT_VERUS_DIR:-}" ]; then
    v="$(version_of "$TOIT_VERUS_DIR")"
    if [ "$v" != "$PIN_VERSION" ]; then
      die "TOIT_VERUS_DIR=$TOIT_VERUS_DIR: its verus reports version '${v:-none}', the pin ($PIN_FILE) says $PIN_VERSION; unset TOIT_VERUS_DIR or point it at Verus $PIN_VERSION"
    fi
    complete "$TOIT_VERUS_DIR" || die "TOIT_VERUS_DIR=$TOIT_VERUS_DIR is not a complete Verus release (verus, rust_verify, cargo-verus, z3, ...)"
    check_toolchain
    echo "$TOIT_VERUS_DIR"
    return
  fi
  if d="$(command -v verus 2> /dev/null)"; then
    d="$(dirname "$(readlink -f "$d")")"
    if [ "$(version_of "$d")" = "$PIN_VERSION" ] && complete "$d"; then
      check_toolchain
      echo "$d"
      return
    fi
  fi
  d="$CACHE_ROOT/$PIN_VERSION"
  if [ ! -d "$d" ]; then
    mkdir -p "$CACHE_ROOT"
    (
      flock 9
      [ -d "$d" ] || fill_cache
    ) 9> "$CACHE_ROOT/.lock" || exit 1
  fi
  v="$(version_of "$d")"
  if [ "$v" != "$PIN_VERSION" ] || ! complete "$d"; then
    die "the cache entry $d is not Verus $PIN_VERSION (its verus reports '${v:-none}'): remove it to have it unpacked again"
  fi
  check_toolchain
  echo "$d"
}

# --- Self-test ------------------------------------------------------------------

self_test() {
  local tmp failed=0 out err dir
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/verus-pin-self-test.XXXXXX")"
  unset TOIT_VERUS_DIR TOIT_VERUS_ARCHIVE
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  load_pin
  ok() { echo "ok    $1"; }
  bad() { echo "FAIL  $1"; failed=1; }
  # A fake release directory whose verus reports VERSION.
  fake_release() {  # DIR VERSION
    mkdir -p "$1"
    printf '#!/bin/sh\nprintf "Verus\\n  Version: %s\\n  Profile: release\\n"\n' "$2" > "$1/verus"
    chmod +x "$1/verus"
    local f
    for f in rust_verify cargo-verus z3 version.json libverus_builtin_macros.so libverus_state_machines_macros.so; do
      : > "$1/$f"
      chmod +x "$1/$f"
    done
  }
  fake_release "$tmp/other" 0.0.0.wrong
  fake_release "$tmp/pinned-on-path" "$PIN_VERSION"
  # The PATH as given (it may hold a verus of any version, or none).
  local base_path="$PATH"

  # 1. Another version first on the PATH: the pinned Verus (cache, archive or
  #    the PATH's own) is found, and it reports the pinned version.
  if dir="$(PATH="$tmp/other:$base_path" "$SELF" 2> "$tmp/1.err")" \
      && [ "$(version_of "$dir")" = "$PIN_VERSION" ] && [ "$dir" != "$tmp/other" ]; then
    ok "another verus first on the PATH: the pinned one is found ($dir)"
  else
    bad "another verus first on the PATH: got '${dir:-}' ($(tr '\n' ' ' < "$tmp/1.err"))"
  fi

  # 2. A verus of the pinned version first on the PATH: its directory.
  if dir="$(PATH="$tmp/pinned-on-path:$base_path" "$SELF" 2> "$tmp/2.err")" && [ "$dir" = "$tmp/pinned-on-path" ]; then
    ok "a verus of the pinned version on the PATH is used"
  else
    bad "a verus of the pinned version on the PATH: got '${dir:-}' ($(tr '\n' ' ' < "$tmp/2.err"))"
  fi

  # 3. TOIT_VERUS_DIR of another version: refused, never used.
  if out="$(TOIT_VERUS_DIR="$tmp/other" "$SELF" 2> "$tmp/3.err")"; then
    bad "TOIT_VERUS_DIR of another version was accepted ($out)"
  elif grep -qF "reports version '0.0.0.wrong', the pin" "$tmp/3.err"; then
    ok "TOIT_VERUS_DIR of another version is refused"
  else
    bad "TOIT_VERUS_DIR of another version: unexpected message: $(cat "$tmp/3.err")"
  fi

  # A small archive with a fake release of the pinned version, and a pin
  # file (a copy of the real one) with its hash.
  mkdir -p "$tmp/arch"
  fake_release "$tmp/arch/$PIN_DIRECTORY" "$PIN_VERSION"
  (cd "$tmp/arch" && if command -v zip > /dev/null; then zip -qr ../fake.zip "$PIN_DIRECTORY"; else bsdtar -a -cf ../fake.zip "$PIN_DIRECTORY"; fi)
  local fake_sha
  fake_sha="$(sha_of "$tmp/fake.zip")"
  sed "s/^sha256 = .*/sha256 = $fake_sha/" "$PIN_FILE" > "$tmp/good.pin"
  sed "s/^sha256 = .*/sha256 = $(printf '%064d' 0)/" "$PIN_FILE" > "$tmp/wrong.pin"
  # An environment without the real archive, cache or PATH verus.
  isolated() {  # CACHE PIN COMMAND...
    local cache="$1" pin="$2"; shift 2
    env -u TOIT_VERUS_DIR -u TOIT_VERUS_ARCHIVE PATH="$tmp/other:$base_path" XDG_CACHE_HOME="$tmp/xdg" \
      TOIT_VERUS_CACHE="$cache" TOIT_VERUS_PIN="$pin" TOIT_VERUS_OFFLINE=1 "$@"
  }

  # 4. A wrong SHA-256 in the pin: the archive is refused, nothing unpacked.
  if out="$(isolated "$tmp/cache4" "$tmp/wrong.pin" TOIT_VERUS_ARCHIVE="$tmp/fake.zip" "$SELF" 2> "$tmp/4.err")"; then
    bad "an archive with another SHA-256 was accepted ($out)"
  elif grep -qF "SHA-256 mismatch: $tmp/fake.zip is $fake_sha" "$tmp/4.err" && [ ! -e "$tmp/cache4/$PIN_VERSION" ] \
      && [ -z "$(find "$tmp/cache4" -mindepth 1 -name '.fill-*' 2> /dev/null)" ]; then
    ok "an archive whose SHA-256 differs from the pin is refused, nothing unpacked"
  else
    bad "wrong SHA-256: unexpected result: $(cat "$tmp/4.err"); cache: $(ls -A "$tmp/cache4" 2> /dev/null | tr '\n' ' ')"
  fi

  # 5. Offline, no archive, an empty cache: fails, naming the pin, the PATH's
  #    verus and how to provide the archive.
  if out="$(isolated "$tmp/cache5" "$PIN_FILE" "$SELF" 2> "$tmp/5.err")"; then
    bad "offline without an archive: succeeded ($out)"
  elif grep -qF "Verus $PIN_VERSION not found: no archive" "$tmp/5.err" \
      && grep -qF "Verus $PIN_VERSION is pinned by $PIN_FILE" "$tmp/5.err" \
      && grep -qF "$tmp/other/verus on the PATH is version 0.0.0.wrong" "$tmp/5.err" \
      && grep -qF "TOIT_VERUS_ARCHIVE=/path/to/$PIN_ARCHIVE" "$tmp/5.err"; then
    ok "offline without an archive and an empty cache: fails with the expected message"
  else
    bad "offline without an archive: unexpected message: $(cat "$tmp/5.err")"
  fi

  # 6. The matching archive: unpacked once into the cache, by two
  #    concurrent runs (one fills, the other waits for the lock).
  isolated "$tmp/cache6" "$tmp/good.pin" TOIT_VERUS_ARCHIVE="$tmp/fake.zip" "$SELF" > "$tmp/6a.out" 2> "$tmp/6a.err" &
  local pid=$!
  local rb=0 ra=0
  isolated "$tmp/cache6" "$tmp/good.pin" TOIT_VERUS_ARCHIVE="$tmp/fake.zip" "$SELF" > "$tmp/6b.out" 2> "$tmp/6b.err" || rb=$?
  wait "$pid" || ra=$?
  if [ "$ra" = 0 ] && [ "$rb" = 0 ] && [ "$(cat "$tmp/6a.out")" = "$tmp/cache6/$PIN_VERSION" ] \
      && [ "$(cat "$tmp/6b.out")" = "$tmp/cache6/$PIN_VERSION" ] \
      && [ "$(cat "$tmp/6a.err" "$tmp/6b.err" | grep -c '^verus_pinned.sh: unpacking')" = 1 ] \
      && [ -z "$(find "$tmp/cache6" -mindepth 1 -maxdepth 1 -name ".fill-*")" ] && [ -x "$tmp/cache6/$PIN_VERSION/verus" ]; then
    ok "an archive with the pinned SHA-256 is unpacked once, by two concurrent runs"
  else
    bad "the matching archive: exit $ra/$rb, out '$(cat "$tmp/6a.out" "$tmp/6b.out" | tr '\n' ' ')', $(cat "$tmp/6a.err" "$tmp/6b.err" | tr '\n' ' '), cache: $(ls -A "$tmp/cache6" | tr '\n' ' ')"
  fi

  # 7. --run puts the pinned directory first on the PATH.
  if out="$(PATH="$tmp/pinned-on-path:$base_path" "$SELF" --run sh -c 'command -v cargo-verus')" \
      && [ "$out" = "$tmp/pinned-on-path/cargo-verus" ]; then
    ok "--run puts the pinned directory first on the PATH"
  else
    bad "--run: cargo-verus is '${out:-}'"
  fi

  if [ "$failed" = 0 ]; then
    echo "verus_pinned.sh self-test passed"
  else
    echo "verus_pinned.sh self-test FAILED"
  fi
  return "$failed"
}

case "${1:-}" in
  "") locate ;;
  --version) load_pin; echo "$PIN_VERSION" ;;
  --run)
    shift
    [ $# -gt 0 ] || die "--run needs a command"
    DIR="$(locate)"
    PATH="$DIR:$PATH" VERUS_Z3_PATH="$DIR/z3" exec "$@"
    ;;
  --self-test) self_test ;;
  -h|--help) sed -n '/^# Locates/,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown argument: $1 (--help)" ;;
esac
