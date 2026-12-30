#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
# Red-team round 6, line L: the loop steps LOOP_REPEAT and LOOP_ARRAY
# (verified/spec/format/19-builtins-proposal.md). The core does not check
# for preemption at a loop step; the verifier requires that a loop step's
# target is an INVOKE_BLOCK (`verifier::loop_calls`), whose frame push is
# where the core checks. Before that rule, a loop whose body does not call
# was accepted and never returned to the scheduler (docs/sandbox-
# guarantee.md, section 7, item 12). The cases replace the body of
# `victim` in repro/loops.toit (compiled untrusted) with assembled code.
#
# Each case runs --untrusted on the normal and the ASan/UBSan build; the
# verdict must be the expected one: `reject` (the install-time verifier) or
# the exact output of an accepted program (without the console prefix of
# a sandbox, "[sandbox N] "; a line without it is marked and does not
# match: ../sandbox-console.sh). No trusted run: a trusted
# program is not verified, and the rejected loops spin by design.
# The verdicts are written to $RES; the battery exits non-zero on an
# unexpected verdict, a crash or a hang. repro/L-results.txt is a recorded
# run. LOOP_* operands are a number: the distance back | (slot << 16).
set -u
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
source "$HERE/../round4/battery-env.sh"
source "$HERE/../sandbox-console.sh"
source "$HERE/../run-status.sh"
if [ ! -x "$ASANRUN" ]; then echo "SKIP line L: no ASan build at $ASANRUN"; exit 0; fi
ASM="$HOSTRUN --project-root tools tools/asm.toit"
BASE="$WORK/loops.snapshot"
TOIT_BYTECODE_FORMAT=2 "$(dirname "$HOSTRUN")/toit.compile" --untrusted -w "$BASE" "$HERE/repro/loops.toit" || exit 2
OUT="$WORK/asmL"
RES="${RES:-$WORK/L-results.txt}"
mkdir -p "$OUT"; : > "$RES"
FILT='primitive\.h\|gc_metadata\|always evaluates'
ASAN_ENV="ASAN_OPTIONS=detect_leaks=false:halt_on_error=1 UBSAN_OPTIONS=halt_on_error=0"
CRASH='AddressSanitizer|runtime error:|SUMMARY: (Address|Undefined)|assertion|FATAL|SIGSEGV|Segmentation'
STATUS=0

verdict () {
  local out="$1"
  local rule
  rule=$(echo "$out" | grep -oE "untrusted program rejected: .*" | head -1 | sed -E 's/method [0-9]+ at bci [0-9]+ \(\+[0-9]+\): //')
  if [ -n "$rule" ]; then echo "reject: $rule"; return; fi
  echo "$out" | grep -qE "VERIFICATION_FAILED" && { echo "reject: VERIFICATION_FAILED"; return; }
  echo "ran: $(echo "$out" | tr '\n' ' ' | sed 's/ *$//' | cut -c1-120)"
}

# case NAME EXPECT [ASM]: EXPECT is `reject` or `out:TEXT` (the output,
# lines joined by spaces). Without ASM the compiled base runs.
case_ () {
  local name="$1" expect="$2" asm="${3:-}"
  local snap="$OUT/$name.snapshot"
  if [ -z "$asm" ]; then
    cp "$BASE" "$snap"
  elif ! $ASM patch "$BASE" "$snap" victim "$asm" >/dev/null 2>"$OUT/$name.err"; then
    echo "[$name] ASM-ERROR: $(grep -v 'always evaluates' "$OUT/$name.err" | head -1)  <<< TOOL" | tee -a "$RES"
    STATUS=1; return
  fi
  local hu au hx ax
  hu=$(timeout 60 "$HOSTRUN" --untrusted "$snap" 2>&1 | untrusted_console | grep -v "$FILT"; exit "${PIPESTATUS[0]}"); hx=$?
  au=$(timeout 120 env $ASAN_ENV "$ASANRUN" --untrusted "$snap" 2>&1 | untrusted_console | grep -v "$FILT"; exit "${PIPESTATUS[0]}"); ax=$?
  local vu va flag=""
  vu=$(verdict "$hu"); va=$(verdict "$au")
  if echo "$hu$au" | grep -qiE "$CRASH"; then flag="$flag  <<< SANITIZER/CRASH"; fi
  flag="$flag$(signal_flag "$hx" "$ax")"
  [ "$hx" = 124 ] || [ "$ax" = 124 ] && flag="$flag  <<< TIMEOUT"
  [ "$vu" != "$va" ] && flag="$flag  <<< NORMAL/ASAN DIFFER ($va)"
  case "$expect" in
    reject) [[ "$vu" == reject:* ]] || flag="$flag  <<< UNEXPECTED (want reject)" ;;
    out:*) [ "$vu" = "ran: ${expect#out:}" ] || flag="$flag  <<< UNEXPECTED (want ${expect#out:})" ;;
  esac
  [ -n "$flag" ] && STATUS=1
  printf '[%s] x{%s/%s} untrusted: %s%s\n' "$name" "$hx" "$ax" "$vu" "$flag" | tee -a "$RES"
}

echo "# Line-L loop-step battery $(date)" | tee -a "$RES"
# The compiler's shape (the library's repeat, called by victim's body).
case_ compiled          'out:it 0 it 1 it 2 done'
# The same shape assembled: [limit, block, counter, result]; the step's
# target is the INVOKE_BLOCK (block parameter, slot 1 after the limit).
case_ handmade-call     'out:it 0 it 1 it 2 done' 'LOAD_SMI_U8 3; LOAD_LOCAL_1; LOAD_SMI_0; LOAD_NULL; BRANCH Lt; INVOKE_BLOCK 2; Lt:; LOOP_REPEAT 65538; POP 3; RETURN_NULL'

# --- Loops that do not call (accepted before the rule). ---
# The counter reset to 0 on every iteration: never ends.
case_ reset-counter     reject 'LOAD_SMI_U8 5; LOAD_NULL; LOAD_SMI_0; LOAD_NULL; LOAD_NULL; POP 2; LOAD_SMI_0; STORE_LOCAL 1; LOOP_REPEAT 65541; RETURN_NULL'
# The largest 32-bit smi as the limit, a body of one POP: 2^30 iterations.
case_ huge-limit        reject 'LOAD_SMI_U32 1073741823; LOAD_NULL; LOAD_SMI_0; LOAD_NULL; LOAD_NULL; POP_1; LOOP_REPEAT 65537; POP 3; RETURN_NULL'
# LOOP_ARRAY with the counter reset ([array, end, block, counter, result]).
case_ array-reset       reject 'LOAD_NULL; LOAD_SMI_U8 5; LOAD_NULL; LOAD_SMI_0; LOAD_NULL; LOAD_NULL; POP 2; LOAD_SMI_0; STORE_LOCAL 1; LOOP_ARRAY 65541; RETURN_NULL'
# A call that is not the block call (INVOKE_STATIC sink): the rule asks
# for an INVOKE_BLOCK (conservative: the compiler emits nothing else).
case_ static-call       reject 'LOAD_SMI_U8 3; LOAD_NULL; LOAD_SMI_0; LOAD_NULL; LOAD_NULL; INVOKE_STATIC @sink; POP_1; LOOP_REPEAT 65540; POP 3; RETURN_NULL'
# The block call skipped by a forward branch at the target.
case_ skip-call         reject 'LOAD_SMI_U8 3; LOAD_LOCAL_1; LOAD_SMI_0; LOAD_LOCAL_1; LOAD_SMI_0; BRANCH Ls; INVOKE_BLOCK 2; Ls:; POP_1; LOOP_REPEAT 65542; POP 3; RETURN_NULL'
# The step branching to itself (distance 0).
case_ self-target       reject 'LOAD_SMI_U8 3; LOAD_NULL; LOAD_SMI_0; LOAD_NULL; LOOP_REPEAT 65536; POP 3; RETURN_NULL'

echo "# done $(date)" | tee -a "$RES"
bad=$(grep -c '<<<' "$RES")
if [ "$STATUS" = 0 ]; then
  echo "battery L: $(grep -c '^\[' "$RES") cases, verdicts as expected, no crash"
else
  echo "battery L: $bad unexpected verdicts or crashes (see $RES)"
fi
exit $STATUS
