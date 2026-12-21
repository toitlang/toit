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

# Locates the SAT solver CaDiCaL pinned by verified/CADICAL-PIN and prints
# the directory that holds its executable `cadical`. The EC618 CBMC
# families of verified/cxx/annotated/run.sh (and their mutants) run CBMC
# with that directory first on the PATH; a `cadical` of another version is
# never used.
#
# The directory is, in this order:
#   1. $TOIT_CADICAL_DIR, if set. Its `cadical --version` must be the pin's,
#      else the script fails (it never falls back silently).
#   2. The directory of the `cadical` on the PATH (symbolic links resolved),
#      if its version is the pin's.
#   3. The cache $TOIT_CADICAL_CACHE/VERSION (default
#      ${XDG_CACHE_HOME:-$HOME/.cache}/toit-sandbox/cadical/VERSION), shared
#      by all worktrees. When it is missing it is built once, under a lock,
#      from the first available source archive: $TOIT_CADICAL_ARCHIVE; the
#      AUR package lean's download (${XDG_CACHE_HOME:-$HOME/.cache}/yay/
#      lean/cadical-VERSION.tar.gz); a download of the pin's URL (the
#      source archive of the release tag on github.com/arminbiere/cadical)
#      unless TOIT_CADICAL_OFFLINE=1. The archive's SHA-256 is checked
#      against the pin before it is unpacked. The build is the solver's own
#      `./configure && make` with the system's C++ compiler (CXX, CXXFLAGS
#      and the like unset), in a directory beside the cache entry; the
#      executable, the license and a note of the build are renamed into
#      place when its version is the pin's.
#
# Usage: verified/tools/cadical_pinned.sh                print the directory
#        verified/tools/cadical_pinned.sh --version      print the pinned version
#        verified/tools/cadical_pinned.sh --run CMD ARG...
#                         run CMD with the directory first on the PATH
#        verified/tools/cadical_pinned.sh --self-test
# Environment: TOIT_CADICAL_DIR, TOIT_CADICAL_CACHE, TOIT_CADICAL_ARCHIVE,
# TOIT_CADICAL_OFFLINE (above); TOIT_CADICAL_PIN, another pin file (the
# self-test's); TOIT_CADICAL_JOBS, make's job count for the build (4).

set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PIN_FILE="$(realpath -m "${TOIT_CADICAL_PIN:-$HERE/../CADICAL-PIN}")"
SELF="$HERE/cadical_pinned.sh"

log() { echo "cadical_pinned.sh: $*" >&2; }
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
  local k
  for k in PIN_VERSION PIN_ARCHIVE PIN_SHA256 PIN_URL PIN_DIRECTORY; do
    [ -n "${!k}" ] || die "$PIN_FILE: no ${k#PIN_} (key = value)"
  done
  case "$PIN_SHA256" in
    *[!0-9a-f]*) die "$PIN_FILE: sha256 is not 64 lower-case hex digits" ;;
  esac
  [ ${#PIN_SHA256} = 64 ] || die "$PIN_FILE: sha256 is not 64 lower-case hex digits"
}

# The version DIR/cadical reports ("" if none).
version_of() {
  [ -x "$1/cadical" ] || return 0
  { "$1/cadical" --version 2> /dev/null || true; } | head -1 | tr -d '[:space:]'
}

CACHE_ROOT="${TOIT_CADICAL_CACHE:-${XDG_CACHE_HOME:-$HOME/.cache}/toit-sandbox/cadical}"
YAY_ARCHIVE_DIR="${XDG_CACHE_HOME:-$HOME/.cache}/yay/lean"

# What `cadical` on the PATH is, for messages.
path_description() {
  local c
  c="$(command -v cadical 2> /dev/null || true)"
  if [ -z "$c" ]; then
    echo "no cadical on the PATH"
  else
    echo "$c on the PATH is version $(version_of "$(dirname "$(readlink -f "$c")")" | sed 's/^$/(unknown)/')"
  fi
}

how_to_provide() {
  cat >&2 << EOF
  CaDiCaL $PIN_VERSION is pinned by $PIN_FILE; $(path_description).
  Provide it in one of these ways:
    - TOIT_CADICAL_ARCHIVE=/path/to/$PIN_ARCHIVE (sha256 $PIN_SHA256),
      downloaded from $PIN_URL;
    - allow the download (unset TOIT_CADICAL_OFFLINE);
    - TOIT_CADICAL_DIR=DIR, a directory with a cadical whose --version is $PIN_VERSION.
  It is built into $CACHE_ROOT/$PIN_VERSION (./configure && make, a C++ compiler needed).
EOF
}

sha_of() { sha256sum "$1" | cut -d' ' -f1; }

# Builds CACHE_ROOT/PIN_VERSION; the caller holds the lock.
fill_cache() {
  local target="$CACHE_ROOT/$PIN_VERSION" archive="" tmp="" sha origin="" yay="$YAY_ARCHIVE_DIR/cadical-$PIN_VERSION.tar.gz"
  tmp="$(mktemp -d "$CACHE_ROOT/.build-$PIN_VERSION.XXXXXX")"
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  if [ -n "${TOIT_CADICAL_ARCHIVE:-}" ]; then
    [ -f "$TOIT_CADICAL_ARCHIVE" ] || die "TOIT_CADICAL_ARCHIVE names no file: $TOIT_CADICAL_ARCHIVE"
    archive="$TOIT_CADICAL_ARCHIVE"
    origin="$archive"
  elif [ -f "$yay" ] && [ "$(sha_of "$yay")" = "$PIN_SHA256" ]; then
    archive="$yay"
    origin="$archive"
  elif [ "${TOIT_CADICAL_OFFLINE:-0}" != 1 ]; then
    log "downloading $PIN_URL"
    if command -v curl > /dev/null; then
      curl -fL --retry 3 -sS -A curl -o "$tmp/$PIN_ARCHIVE" "$PIN_URL" || { how_to_provide; die "the download of $PIN_URL failed"; }
    elif command -v wget > /dev/null; then
      wget -q -U wget -O "$tmp/$PIN_ARCHIVE" "$PIN_URL" || { how_to_provide; die "the download of $PIN_URL failed"; }
    else
      how_to_provide; die "neither curl nor wget for the download"
    fi
    archive="$tmp/$PIN_ARCHIVE"
    origin="$PIN_URL"
  else
    how_to_provide
    die "CaDiCaL $PIN_VERSION not found: no archive (TOIT_CADICAL_ARCHIVE, $yay) and TOIT_CADICAL_OFFLINE=1"
  fi
  sha="$(sha_of "$archive")"
  if [ "$sha" != "$PIN_SHA256" ]; then
    how_to_provide
    die "SHA-256 mismatch: $archive is $sha, the pin says $PIN_SHA256; not unpacked"
  fi
  mkdir "$tmp/src" "$tmp/out"
  tar -xzf "$archive" -C "$tmp/src" || die "tar -xzf $archive failed"
  local src="$tmp/src/$PIN_DIRECTORY"
  [ -x "$src/configure" ] || die "$archive has no $PIN_DIRECTORY/configure"
  log "building CaDiCaL $PIN_VERSION from $archive (./configure && make; on a failure the log is kept as $CACHE_ROOT/build-$PIN_VERSION.log)"
  local start=$SECONDS
  if ! (unset CXX CXXFLAGS CPPFLAGS LDFLAGS MAKEFLAGS MFLAGS
         cd "$src" && ./configure && make -j "${TOIT_CADICAL_JOBS:-4}") > "$tmp/build.log" 2>&1; then
    cp "$tmp/build.log" "$CACHE_ROOT/build-$PIN_VERSION.log"
    tail -20 "$tmp/build.log" >&2
    die "building CaDiCaL $PIN_VERSION failed (log: $CACHE_ROOT/build-$PIN_VERSION.log)"
  fi
  [ -x "$src/build/cadical" ] || die "the build of $archive made no build/cadical"
  cp "$src/build/cadical" "$tmp/out/cadical"
  [ -f "$src/LICENSE" ] && cp "$src/LICENSE" "$tmp/out/LICENSE"
  local v
  v="$(version_of "$tmp/out")"
  [ "$v" = "$PIN_VERSION" ] || die "the cadical built from $archive reports version '$v', the pin says $PIN_VERSION"
  {
    echo "version = $PIN_VERSION"
    echo "archive = $origin"
    echo "sha256 = $sha"
    echo "built = $(date -Is) in $((SECONDS - start)) s"
    sed -n 's/^\(CXX\|CXXFLAGS\|LDFLAGS\)=/\1 = /p' "$src/build/makefile" 2> /dev/null
    echo "compiler = $({ "$(sed -n 's/^CXX=//p' "$src/build/makefile" | cut -d' ' -f1)" --version 2> /dev/null || true; } | head -1)"
  } > "$tmp/out/BUILD-INFO"
  mv -T "$tmp/out" "$target"
  log "built $target in $((SECONDS - start)) s"
  rm -rf "$tmp"
  trap - EXIT
}

locate() {
  load_pin
  local d v
  if [ -n "${TOIT_CADICAL_DIR:-}" ]; then
    v="$(version_of "$TOIT_CADICAL_DIR")"
    if [ "$v" != "$PIN_VERSION" ]; then
      die "TOIT_CADICAL_DIR=$TOIT_CADICAL_DIR: its cadical reports version '${v:-none}', the pin ($PIN_FILE) says $PIN_VERSION; unset TOIT_CADICAL_DIR or point it at CaDiCaL $PIN_VERSION"
    fi
    echo "$TOIT_CADICAL_DIR"
    return
  fi
  if d="$(command -v cadical 2> /dev/null)"; then
    d="$(dirname "$(readlink -f "$d")")"
    if [ "$(version_of "$d")" = "$PIN_VERSION" ]; then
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
  if [ "$v" != "$PIN_VERSION" ]; then
    die "the cache entry $d is not CaDiCaL $PIN_VERSION (its cadical reports '${v:-none}'): remove it to have it built again"
  fi
  echo "$d"
}

# --- Self-test ------------------------------------------------------------------

self_test() {
  local tmp failed=0 out dir
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/cadical-pin-self-test.XXXXXX")"
  unset TOIT_CADICAL_DIR TOIT_CADICAL_ARCHIVE
  # shellcheck disable=SC2064
  trap "rm -rf '$tmp'" EXIT
  load_pin
  ok() { echo "ok    $1"; }
  bad() { echo "FAIL  $1"; failed=1; }
  # A fake solver directory whose cadical reports VERSION.
  fake_solver() {  # DIR VERSION
    mkdir -p "$1"
    printf '#!/bin/sh\necho %s\n' "$2" > "$1/cadical"
    chmod +x "$1/cadical"
  }
  fake_solver "$tmp/other" 0.0.0-wrong
  fake_solver "$tmp/pinned-on-path" "$PIN_VERSION"
  # The PATH as given (it may hold a cadical of any version, or none).
  local base_path="$PATH"

  # 1. Another version first on the PATH: the pinned CaDiCaL (cache, build
  #    or the PATH's own) is found, and it reports the pinned version.
  if dir="$(PATH="$tmp/other:$base_path" "$SELF" 2> "$tmp/1.err")" \
      && [ "$(version_of "$dir")" = "$PIN_VERSION" ] && [ "$dir" != "$tmp/other" ]; then
    ok "another cadical first on the PATH: the pinned one is found ($dir)"
  else
    bad "another cadical first on the PATH: got '${dir:-}' ($(tr '\n' ' ' < "$tmp/1.err"))"
  fi

  # 2. A cadical of the pinned version first on the PATH: its directory.
  if dir="$(PATH="$tmp/pinned-on-path:$base_path" "$SELF" 2> "$tmp/2.err")" && [ "$dir" = "$tmp/pinned-on-path" ]; then
    ok "a cadical of the pinned version on the PATH is used"
  else
    bad "a cadical of the pinned version on the PATH: got '${dir:-}' ($(tr '\n' ' ' < "$tmp/2.err"))"
  fi

  # 3. TOIT_CADICAL_DIR of another version: refused, never used.
  if out="$(TOIT_CADICAL_DIR="$tmp/other" "$SELF" 2> "$tmp/3.err")"; then
    bad "TOIT_CADICAL_DIR of another version was accepted ($out)"
  elif grep -qF "reports version '0.0.0-wrong', the pin" "$tmp/3.err"; then
    ok "TOIT_CADICAL_DIR of another version is refused"
  else
    bad "TOIT_CADICAL_DIR of another version: unexpected message: $(cat "$tmp/3.err")"
  fi

  # Small source archives: their configure and makefile make a build/cadical
  # that reports the pinned version (fake.tar.gz) or another one
  # (liar.tar.gz); pin files (copies of the real one) with their hashes.
  fake_source() {  # ARCHIVE VERSION
    local d="$tmp/src-$2/$PIN_DIRECTORY"
    mkdir -p "$d"
    printf '#!/bin/sh\nmkdir -p build\nprintf "CXX=c++\\nCXXFLAGS=-O3\\n" > build/makefile\n' > "$d/configure"
    chmod +x "$d/configure"
    printf 'all:\n\tprintf "#!/bin/sh\\necho %s\\n" > build/cadical\n\tchmod +x build/cadical\n' "$2" > "$d/makefile"
    : > "$d/LICENSE"
    tar -czf "$1" -C "$tmp/src-$2" "$PIN_DIRECTORY"
  }
  fake_source "$tmp/fake.tar.gz" "$PIN_VERSION"
  fake_source "$tmp/liar.tar.gz" 9.9.9
  local fake_sha liar_sha
  fake_sha="$(sha_of "$tmp/fake.tar.gz")"
  liar_sha="$(sha_of "$tmp/liar.tar.gz")"
  sed "s/^sha256 = .*/sha256 = $fake_sha/" "$PIN_FILE" > "$tmp/good.pin"
  sed "s/^sha256 = .*/sha256 = $liar_sha/" "$PIN_FILE" > "$tmp/liar.pin"
  sed "s/^sha256 = .*/sha256 = $(printf '%064d' 0)/" "$PIN_FILE" > "$tmp/wrong.pin"
  # An environment without the real archive, cache or PATH cadical.
  isolated() {  # CACHE PIN COMMAND...
    local cache="$1" pin="$2"; shift 2
    env -u TOIT_CADICAL_DIR -u TOIT_CADICAL_ARCHIVE PATH="$tmp/other:$base_path" XDG_CACHE_HOME="$tmp/xdg" \
      TOIT_CADICAL_CACHE="$cache" TOIT_CADICAL_PIN="$pin" TOIT_CADICAL_OFFLINE=1 "$@"
  }

  # 4. A wrong SHA-256 in the pin: the archive is refused, nothing built.
  if out="$(isolated "$tmp/cache4" "$tmp/wrong.pin" TOIT_CADICAL_ARCHIVE="$tmp/fake.tar.gz" "$SELF" 2> "$tmp/4.err")"; then
    bad "an archive with another SHA-256 was accepted ($out)"
  elif grep -qF "SHA-256 mismatch: $tmp/fake.tar.gz is $fake_sha" "$tmp/4.err" && [ ! -e "$tmp/cache4/$PIN_VERSION" ] \
      && [ -z "$(find "$tmp/cache4" -mindepth 1 -name '.build-*' 2> /dev/null)" ]; then
    ok "an archive whose SHA-256 differs from the pin is refused, nothing built"
  else
    bad "wrong SHA-256: unexpected result: $(cat "$tmp/4.err"); cache: $(ls -A "$tmp/cache4" 2> /dev/null | tr '\n' ' ')"
  fi

  # 5. Offline, no archive, an empty cache: fails, naming the pin, the PATH's
  #    cadical and how to provide the archive.
  if out="$(isolated "$tmp/cache5" "$PIN_FILE" "$SELF" 2> "$tmp/5.err")"; then
    bad "offline without an archive: succeeded ($out)"
  elif grep -qF "CaDiCaL $PIN_VERSION not found: no archive" "$tmp/5.err" \
      && grep -qF "CaDiCaL $PIN_VERSION is pinned by $PIN_FILE" "$tmp/5.err" \
      && grep -qF "$tmp/other/cadical on the PATH is version 0.0.0-wrong" "$tmp/5.err" \
      && grep -qF "TOIT_CADICAL_ARCHIVE=/path/to/$PIN_ARCHIVE" "$tmp/5.err"; then
    ok "offline without an archive and an empty cache: fails with the expected message"
  else
    bad "offline without an archive: unexpected message: $(cat "$tmp/5.err")"
  fi

  # 6. The matching archive: built once into the cache, by two concurrent
  #    runs (one builds, the other waits for the lock).
  isolated "$tmp/cache6" "$tmp/good.pin" TOIT_CADICAL_ARCHIVE="$tmp/fake.tar.gz" "$SELF" > "$tmp/6a.out" 2> "$tmp/6a.err" &
  local pid=$!
  local rb=0 ra=0
  isolated "$tmp/cache6" "$tmp/good.pin" TOIT_CADICAL_ARCHIVE="$tmp/fake.tar.gz" "$SELF" > "$tmp/6b.out" 2> "$tmp/6b.err" || rb=$?
  wait "$pid" || ra=$?
  if [ "$ra" = 0 ] && [ "$rb" = 0 ] && [ "$(cat "$tmp/6a.out")" = "$tmp/cache6/$PIN_VERSION" ] \
      && [ "$(cat "$tmp/6b.out")" = "$tmp/cache6/$PIN_VERSION" ] \
      && [ "$(cat "$tmp/6a.err" "$tmp/6b.err" | grep -c '^cadical_pinned.sh: building')" = 1 ] \
      && [ -z "$(find "$tmp/cache6" -mindepth 1 -maxdepth 1 -name ".build-*")" ] \
      && [ "$(version_of "$tmp/cache6/$PIN_VERSION")" = "$PIN_VERSION" ] \
      && grep -qx "sha256 = $fake_sha" "$tmp/cache6/$PIN_VERSION/BUILD-INFO"; then
    ok "an archive with the pinned SHA-256 is built once, by two concurrent runs"
  else
    bad "the matching archive: exit $ra/$rb, out '$(cat "$tmp/6a.out" "$tmp/6b.out" | tr '\n' ' ')', $(cat "$tmp/6a.err" "$tmp/6b.err" | tr '\n' ' '), cache: $(ls -A "$tmp/cache6" | tr '\n' ' ')"
  fi

  # 7. An archive (with the pin's hash) whose cadical reports another
  #    version: refused, nothing put into place.
  if out="$(isolated "$tmp/cache7" "$tmp/liar.pin" TOIT_CADICAL_ARCHIVE="$tmp/liar.tar.gz" "$SELF" 2> "$tmp/7.err")"; then
    bad "a build reporting another version was accepted ($out)"
  elif grep -qF "reports version '9.9.9', the pin says $PIN_VERSION" "$tmp/7.err" && [ ! -e "$tmp/cache7/$PIN_VERSION" ] \
      && [ -z "$(find "$tmp/cache7" -mindepth 1 -name '.build-*' 2> /dev/null)" ]; then
    ok "a build whose cadical reports another version is refused, nothing put into place"
  else
    bad "a build of another version: unexpected result: $(cat "$tmp/7.err"); cache: $(ls -A "$tmp/cache7" 2> /dev/null | tr '\n' ' ')"
  fi

  # 8. --run puts the pinned directory first on the PATH.
  if out="$(PATH="$tmp/pinned-on-path:$base_path" "$SELF" --run sh -c 'command -v cadical')" \
      && [ "$out" = "$tmp/pinned-on-path/cadical" ]; then
    ok "--run puts the pinned directory first on the PATH"
  else
    bad "--run: cadical is '${out:-}'"
  fi

  if [ "$failed" = 0 ]; then
    echo "cadical_pinned.sh self-test passed"
  else
    echo "cadical_pinned.sh self-test FAILED"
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
    PATH="$DIR:$PATH" exec "$@"
    ;;
  --self-test) self_test ;;
  -h|--help) sed -n '/^# Locates/,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' ;;
  *) die "unknown argument: $1 (--help)" ;;
esac
