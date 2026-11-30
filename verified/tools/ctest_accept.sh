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

# Decides which of the failures in the output of a ctest run the gate
# accepts (verified/gate.sh, part ctest-host). Prints one line per failure
# and exits 0 only when every failure is accepted:
#   - "known environmental failure": the test is in KNOWN and failed (the
#     multicast test the sandboxed host cannot run);
#   - "RERUN": the test carries the ctest label `flaky` (it talks to servers
#     on the internet; tests/fail.cmake) and failed or timed out in the
#     parallel run. It is run again, alone, up to three times, and accepted
#     only when one of the runs passes. The line names it, so a flaky test
#     is never accepted silently;
#   - anything else is "not accepted": a test not listed, a test that did
#     not run, and an unlabelled test, whatever its failure.
#
# Usage: ctest_accept.sh --out FILE --known "NAME ..." --flaky "NAME ..."
#                        [--host BUILD-DIR]
#   FILE      the output of the ctest run (its "The following tests FAILED:"
#             list is read)
#   BUILD-DIR where `ctest` reruns a test (its exit status decides). The
#             environment variable CTEST_ACCEPT_RERUN, when set, is a
#             command that is run with the test's name instead.
#        ctest_accept.sh --self-test
# Exit status 0 when every failure is accepted, 1 otherwise, 2 on usage.

set -uo pipefail

RERUNS=3

rerun_once() {
  local name="$1" host="$2" re
  if [ -n "${CTEST_ACCEPT_RERUN:-}" ]; then
    $CTEST_ACCEPT_RERUN "$name" > /dev/null 2>&1
    return
  fi
  # ctest -R takes a regular expression; the names have '.', '+' and '-'.
  re=$(printf '%s' "$name" | sed -E 's/[][\.^$*+?(){}|]/\\&/g')
  (cd "$host" && ctest --timeout 600 -R "^${re}\$" > /dev/null 2>&1)
}

accept() {
  local out="$1" known="$2" flaky="$3" host="$4" bad=0 line name kind i ok
  while read -r line; do
    # "419 - tests/udp-reuse-port-test.toit (Failed)"
    name=$(sed -nE 's/^[0-9]+ - (.*) \([^()]*\)( +[A-Za-z0-9_ -]+)?$/\1/p' <<< "$line")
    kind=$(sed -nE 's/^[0-9]+ - .* \(([^()]*)\)( +[A-Za-z0-9_ -]+)?$/\1/p' <<< "$line")
    if [ -n "$name" ] && [ "$kind" = Failed ] && [[ " $known " == *" $name "* ]]; then
      echo "known environmental failure: $name"
    elif [ -n "$name" ] && { [ "$kind" = Failed ] || [ "$kind" = Timeout ]; } \
        && [[ " $flaky " == *" $name "* ]]; then
      ok=0
      for i in $(seq 1 "$RERUNS"); do
        if rerun_once "$name" "$host"; then ok=$i; break; fi
      done
      if [ "$ok" -gt 0 ]; then
        echo "gate: RERUN: $name ($kind in the parallel run; flaky, passed alone on rerun $ok of up to $RERUNS)"
      else
        echo "gate: not accepted: $line (flaky, failed all $RERUNS reruns alone)"
        bad=1
      fi
    else
      echo "gate: not accepted: $line"
      bad=1
    fi
  done < <(sed -n '/^The following tests FAILED:/,/^Errors while running/p' "$out" | grep -E '^[[:space:]]+[0-9]+ - ')
  if ! grep -q '^The following tests FAILED:' "$out"; then
    echo "gate: ctest failed without a list of failed tests"
    bad=1
  fi
  return $bad
}

self_test() {
  local dir rc=0
  dir=$(mktemp -d "${TMPDIR:-/tmp}/ctest-accept.XXXXXX") || return 2
  trap 'rm -rf "$dir"' RETURN
  # The rerun command: passes for names listed in $dir/pass, and for names
  # in $dir/pass-late from its third call on; $dir/calls counts the calls.
  cat > "$dir/rerun.sh" <<'RERUN'
#!/usr/bin/env bash
d=$(dirname "$0"); n=$1
echo "$n" >> "$d/calls"
c=$(grep -cxF -- "$n" "$d/calls")
grep -qxF -- "$n" "$d/pass" && exit 0
grep -qxF -- "$n" "$d/pass-late" && [ "$c" -ge 3 ] && exit 0
exit 1
RERUN
  chmod +x "$dir/rerun.sh"
  export CTEST_ACCEPT_RERUN="$dir/rerun.sh"
  local known="tests/known.toit" flaky="tests/net-a.toit tests/net-b.toit"

  # expect_case LABEL STATUS OUTPUT-REGEX RERUN-CALLS
  expect_case() {
    local label="$1" want="$2" re="$3" calls="$4" got res n
    res=$(accept "$dir/out" "$known" "$flaky" "$dir" 2>&1); got=$?
    n=$(wc -l < "$dir/calls")
    if [ "$got" != "$want" ] || ! grep -qE -- "$re" <<< "$res" || [ "$n" != "$calls" ]; then
      echo "self-test FAIL: $label (status $got, want $want; $n reruns, want $calls)"
      sed 's/^/    /' <<< "$res"
      rc=1
    else
      echo "self-test ok: $label"
    fi
    : > "$dir/calls"; : > "$dir/pass"; : > "$dir/pass-late"
  }
  # failed LINE...: a ctest output with this list of failures.
  failed() {
    { echo "99% tests passed, 1 tests failed out of 400"; echo; echo "The following tests FAILED:"
      printf '\t%s\n' "$@"; echo "Errors while running CTest"; } > "$dir/out"
  }
  : > "$dir/calls"; : > "$dir/pass"; : > "$dir/pass-late"

  failed "419 - tests/known.toit (Failed)"
  expect_case "known environmental failure" 0 "known environmental failure: tests/known.toit" 0
  failed "419 - tests/known.toit (Timeout)"
  expect_case "known test that timed out is not accepted" 1 "not accepted" 0
  failed "12 - tests/unmarked.toit (Failed)"
  echo tests/unmarked.toit > "$dir/pass"
  expect_case "unmarked test is not rerun, however it would pass" 1 "not accepted: 12 - tests/unmarked.toit" 0
  failed "12 - tests/unmarked.toit (Timeout)"
  expect_case "unmarked timeout" 1 "not accepted" 0
  failed "30 - tests/net-a.toit (Timeout)"
  echo tests/net-a.toit > "$dir/pass"
  expect_case "flaky timeout that passes on the first rerun" 0 "RERUN: tests/net-a.toit .*rerun 1 of up to 3" 1
  # ctest prints a test's labels after the result; the gate's own TLS
  # timeout looked like this and was not recognized.
  failed "30 - tests/net-a.toit (Timeout)         flaky"
  echo tests/net-a.toit > "$dir/pass"
  expect_case "flaky timeout printed with its label" 0 "RERUN: tests/net-a.toit .*rerun 1 of up to 3" 1
  failed "12 - tests/unmarked.toit (Failed)  slow"
  echo tests/unmarked.toit > "$dir/pass"
  expect_case "unmarked test printed with another label" 1 "not accepted: 12 - tests/unmarked.toit" 0
  failed "419 - tests/known.toit (Failed) flaky"
  expect_case "known failure printed with a label" 0 "known environmental failure: tests/known.toit" 0
  failed "30 - tests/net-a.toit (Failed)"
  echo tests/net-a.toit > "$dir/pass-late"
  expect_case "flaky failure that passes on the third rerun" 0 "RERUN: tests/net-a.toit .*rerun 3 of up to 3" 3
  failed "30 - tests/net-a.toit (Failed)"
  expect_case "flaky test that fails every rerun" 1 "not accepted: 30 - tests/net-a.toit.*failed all 3 reruns" 3
  failed "30 - tests/net-a.toit (Not Run)"
  echo tests/net-a.toit > "$dir/pass"
  expect_case "flaky test that did not run" 1 "not accepted" 0
  failed "30 - tests/net-a.toit (Failed)" "12 - tests/unmarked.toit (Failed)" "419 - tests/known.toit (Failed)"
  echo tests/net-a.toit > "$dir/pass"
  expect_case "one unmarked failure among accepted ones" 1 "not accepted: 12 - tests/unmarked.toit" 1
  echo "no list here" > "$dir/out"
  expect_case "no list of failures" 1 "without a list" 0
  # A name that only contains a flaky name is not that test.
  failed "30 - tests/net-a.toit.extra (Failed)"
  echo tests/net-a.toit.extra > "$dir/pass"
  expect_case "a name that contains a flaky name" 1 "not accepted" 0
  return $rc
}

if [ "${1:-}" = --self-test ]; then
  self_test
  exit $?
fi

OUT="" KNOWN="" FLAKY="" HOST="."
while [ $# -gt 0 ]; do
  case "$1" in
    --out) shift; OUT="${1:-}" ;;
    --known) shift; KNOWN="${1:-}" ;;
    --flaky) shift; FLAKY="${1:-}" ;;
    --host) shift; HOST="${1:-}" ;;
    -h|--help) sed -n '/^# Decides/,/^# Exit status/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "Unknown argument: $1" >&2; exit 2 ;;
  esac
  shift
done
[ -f "$OUT" ] || { echo "ctest_accept: --out FILE is required and must exist" >&2; exit 2; }
accept "$OUT" "$KNOWN" "$FLAKY" "$HOST"
