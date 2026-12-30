# Copyright (C) 2026 Toit contributors.
# The trace of an untrusted run, decoded for the batteries (sourced).
#
# Since fix/host-trace-console (system/containers.toit) the system process
# no longer decodes a sandbox's trace on the host: an uncaught exception of
# a sandboxed program reaches the console as on a device, four fixed lines
# and "jag decode <base64>". The batteries that judge a run by its error
# (heap's INVALID, the pinned heap cases) decode that line themselves, with
# the SDK's own decoder (`toit decode --snapshot`). (A trusted run's trace
# is decoded by the system process; when that decoding fails, it prints the
# same base64 line, see battery T.)
#
# The decoded text is data for the comparison, never console output: every
# line `untrusted_trace` prints starts with "{decoded} ", and the batteries
# keep it apart from the console lines (which still go through
# untrusted_console). The message is the output of a hostile program, so
# the decoding is bounded: at most TRACE_MAX_MESSAGES messages per run, a
# message of at most TRACE_MAX_BASE64 base64 characters, a timeout of
# TRACE_TIMEOUT seconds per decoder run, at most TRACE_MAX_LINES lines and
# 16 KB of decoder output per message, and the decoder runs with its own
# empty HOME (it does not search the user's snapshot directories).
# If the decoder fails with the snapshot (it throws "Unknown method" for a
# frame it can't place, as in a crafted program), the message is decoded
# once more without it (error name and data, no frames), after the line
# "{decoded} (without the snapshot: ...)". A message that is too long, not
# base64, or that the decoder refuses or does not decode in time gives
# "{decoded} TRACE-UNDECODABLE (<reason>)", a verdict of its own, never
# nothing.
TRACE_MAX_MESSAGES=${TRACE_MAX_MESSAGES:-4}
TRACE_MAX_BASE64=${TRACE_MAX_BASE64:-65536}
TRACE_TIMEOUT=${TRACE_TIMEOUT:-30}
TRACE_MAX_LINES=${TRACE_MAX_LINES:-64}

# trace_decode_ TOIT HOME B64 [SNAPSHOT]: one bounded decoder run; the
# decoder's exit status (124: timed out; an empty output counts as 1).
trace_decode_ () {
  local toit="$1" home="$2" b64="$3" snapshot="${4:-}" out rc
  local args=(decode --force-plain)
  [ -n "$snapshot" ] && args+=(--snapshot "$snapshot")
  out=$(HOME="$home" XDG_STATE_HOME="$home/state" XDG_CACHE_HOME="$home/cache" XDG_CONFIG_HOME="$home/config" \
      timeout "$TRACE_TIMEOUT" "$toit" "${args[@]}" -- "$b64" 2>&1 </dev/null \
      | head -n "$TRACE_MAX_LINES" | head -c 16384; exit "${PIPESTATUS[0]}")
  rc=$?
  [ "$rc" = 0 ] && [ -z "$out" ] && rc=1
  [ "$rc" = 0 ] && printf '%s\n' "$out" | sed 's/^/{decoded} /'
  return "$rc"
}

# untrusted_trace TOIT SNAPSHOT: stdin is the raw output of a run of
# SNAPSHOT; TOIT is the SDK's `toit` executable. Prints the decoded lines
# of each "jag decode" line, "{decoded} "-marked, or nothing when the run
# printed no trace.
untrusted_trace () {
  local toit="$1" snapshot="$2" line b64 rc rc2 n=0
  local home
  home="$(mktemp -d "${TMPDIR:-/tmp}/trace-home.XXXXXX")" || { echo "{decoded} TRACE-UNDECODABLE (no temporary directory)"; return; }
  while IFS= read -r line; do
    case "$line" in
      "jag decode "*) ;;
      *) continue ;;
    esac
    n=$((n + 1))
    if [ "$n" -gt "$TRACE_MAX_MESSAGES" ]; then
      echo "{decoded} TRACE-UNDECODABLE (more than $TRACE_MAX_MESSAGES traces)"
      break
    fi
    b64="${line#jag decode }"
    if [ "${#b64}" -gt "$TRACE_MAX_BASE64" ]; then
      echo "{decoded} TRACE-UNDECODABLE (message longer than $TRACE_MAX_BASE64 characters)"
      continue
    fi
    if ! [[ "$b64" =~ ^[A-Za-z0-9+/]+=*$ ]]; then
      echo "{decoded} TRACE-UNDECODABLE (not base64)"
      continue
    fi
    trace_decode_ "$toit" "$home" "$b64" "$snapshot"; rc=$?
    [ "$rc" = 0 ] && continue
    if [ "$rc" = 124 ]; then
      echo "{decoded} TRACE-UNDECODABLE (decoder timed out after $TRACE_TIMEOUT s)"
      continue
    fi
    echo "{decoded} (without the snapshot: its decoder exit $rc)"
    trace_decode_ "$toit" "$home" "$b64"; rc2=$?
    if [ "$rc2" = 124 ]; then
      echo "{decoded} TRACE-UNDECODABLE (decoder timed out after $TRACE_TIMEOUT s)"
    elif [ "$rc2" != 0 ]; then
      echo "{decoded} TRACE-UNDECODABLE (decoder exit $rc, without the snapshot $rc2)"
    fi
  done
  rm -rf "$home"
}

# sdk_toit TOIT_RUN: the SDK's `toit` executable next to the toit.run of a
# build (sdk/lib/toit/bin/toit.run -> sdk/bin/toit).
sdk_toit () {
  echo "$(dirname "$1")/../../../bin/toit"
}
