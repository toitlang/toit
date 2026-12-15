#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# mc-recheck.sh CLAIMS DROP COMMAND...: the recheck of an ESBMC job whose
# first violation was another property than the one it expects (run.sh
# mc_expected_violation; README, "Mutation coverage": how a mutant's verdict
# is decided). COMMAND is the job's ESBMC command line. Runs it once more
# with every claim except the claims of the harness assertions whose
# messages are the lines of the file DROP: ESBMC's own checks (overflow,
# bounds, pointers, the unwinding assertions) and every other assertion
# stay; a dropped assertion is never assumed (ESBMC's --claim drops the
# claims it does not select).
#
# The claims are listed once (ESBMC --show-claims, with and without
# --no-assertions) into CLAIMS.all and CLAIMS.builtin. A claim is dropped
# when its message is a line of DROP, it is no claim of the --no-assertions
# listing (that is, a user assertion, not one of ESBMC's checks), and its
# location is a harness file: ../harness/ (run.sh's directory is
# verified/cxx/annotated) or under $MC_RECHECK_WORK (the inputs run.sh
# prepares from the sources, which the harness includes), but not its
# mutated or substituted copies of src/ (mutant-src/, variant-src/). The
# listing must number its claims 1 to N (a claim the parser missed would
# be dropped by --claim).
#
# Exit status: ESBMC's (0: the remaining claims hold, 1: a violation), or 3
# when the listing fails or no claim is dropped (a message of DROP that is
# no harness assertion: then the recheck would only repeat the job).
set -uo pipefail
claims="$1" drop="$2"
shift 2
if [ ! -s "$claims.all" ] || [ ! -s "$claims.builtin" ]; then
  "$@" --show-claims > "$claims.all" 2>&1 &&
    "$@" --show-claims --no-assertions > "$claims.builtin" 2>&1 || {
      echo "mc-recheck: the claim listing failed (see $claims.all, $claims.builtin)"
      exit 3
    }
fi
# Prints "TOTAL DROPPED MISSING" (MISSING: the messages of DROP that drop
# no claim, separated by |), then the numbers of the claims to keep, one
# per line.
selection=$(MC_RECHECK_WORK="${MC_RECHECK_WORK:-/nonexistent}" awk '
  BEGIN { work = ENVIRON["MC_RECHECK_WORK"] "/" }
  FILENAME == ARGV[1] { drop[$0] = 1; next }
  /^Claim [0-9]+:$/ { n = substr($2, 1, length($2) - 1); state = 1; next }
  state == 1 { loc = $0; state = 2; next }
  state == 2 {
    state = 0
    msg = substr($0, 3)
    if (FILENAME == ARGV[2]) { builtin[loc "\t" msg] = 1; next }
    total++
    harness = index(loc, "  file ../harness/") == 1 ||
      (index(loc, "  file " work) == 1 && index(loc, "  file " work "mutant-src/") != 1 && index(loc, "  file " work "variant-src/") != 1)
    if (n != total) gap = 1
    if ((msg in drop) && !((loc "\t" msg) in builtin) && harness) { dropped++; used[msg] = 1 }
    else keep[++kept] = n
  }
  END {
    missing = ""
    for (m in drop) if (!(m in used)) missing = missing (missing == "" ? "" : "|") m
    if (gap) missing = "(the claim listing is not numbered 1 to " total ")"
    print total + 0, dropped + 0, missing
    for (i = 1; i <= kept; i++) print keep[i]
  }' "$drop" "$claims.builtin" "$claims.all")
read -r total dropped missing <<< "${selection%%$'\n'*}"
if [ -n "$missing" ] || [ "${total:-0}" -le "${dropped:-0}" ]; then
  echo "mc-recheck: no harness assertion to drop of: ${missing:-every claim} ($total claims)"
  exit 3
fi
args=()
while read -r n; do args+=(--claim "$n"); done < <(tail -n +2 <<< "$selection")
echo "mc-recheck: $((total - dropped)) of $total claims; dropped the $dropped claims of: $(paste -sd'|' "$drop")"
exec "$@" "${args[@]}"
