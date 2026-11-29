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

# The recorded times of the residual C++ matrix's model-checker jobs: reads
# timing tables (model-check-fast.tsv / -slow.tsv, written by
# verified/cxx/annotated/run.sh; the gate logs keep a copy of the gate
# worktree's, each the whole history), drops duplicate rows (the same job
# at the same date), and prints per job, over its last N runs with a
# verdict or a timeout: the count, the minimum, median and maximum wall
# time, the number of no-verdicts, and the largest resident peak. The
# minimum is the best estimate of the job's time alone (the rows record no
# machine load before 2026-11-28; newer rows carry `load=` in their
# detail).
#
# With --rule SECONDS it lists the fast-tier jobs whose minimum exceeds
# SECONDS: the jobs the tier rule of model-check-jobs.sh puts in the slow
# tier.
#
# Usage: mc_times.sh [--last N] [--since DATE] [--tier fast|slow] [--rule SECONDS] TSV...
#   N defaults to 20; DATE is an ISO date (rows before it are ignored).

set -euo pipefail
LAST=20
SINCE=""
TIER=fast
RULE=""
while [ $# -gt 0 ]; do
  case "$1" in
    --last) shift; LAST="$1" ;;
    --since) shift; SINCE="$1" ;;
    --tier) shift; TIER="$1" ;;
    --rule) shift; RULE="$1" ;;
    -h|--help) sed -n '/^# The recorded times/,/^#   N defaults/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) break ;;
  esac
  shift
done
[ $# -gt 0 ] || { echo "Usage: mc_times.sh [--last N] [--since DATE] [--tier fast|slow] [--rule SECONDS] TSV..." >&2; exit 2; }

# job date seconds verdict rss, deduplicated, in date order.
awk -F'\t' -v tier="$TIER" -v since="$SINCE" '
  $1 == "job" || $2 != tier { next }
  $3 != "pass" && $3 != "noverdict" && $3 != "fail" { next }
  since != "" && $9 < since { next }
  { key = $1 "\t" $9; if (key in seen) next; seen[key] = 1
    print $9 "\t" $1 "\t" $4 "\t" $3 "\t" $5 }' "$@" \
  | sort \
  | awk -F'\t' -v last="$LAST" -v rule="$RULE" '
    {
      job = $2; n[job]++; i = n[job]
      t[job, i] = $3 + 0; v[job, i] = $4; r[job, i] = $5 + 0
    }
    END {
      for (job in n) {
        from = n[job] > last ? n[job] - last + 1 : 1
        m = 0; nv = 0; peak = 0; delete s
        for (i = from; i <= n[job]; i++) {
          s[++m] = t[job, i]
          if (v[job, i] == "noverdict") nv++
          if (r[job, i] > peak) peak = r[job, i]
        }
        # Sort the m times (insertion sort: m <= last).
        for (a = 2; a <= m; a++) { x = s[a]; b = a - 1; while (b >= 1 && s[b] > x) { s[b + 1] = s[b]; b-- } s[b + 1] = x }
        median = (m % 2) ? s[(m + 1) / 2] : (s[m / 2] + s[m / 2 + 1]) / 2
        line = sprintf("%-46s %4d %8.1f %8.1f %8.1f %4d %8.2f", job, m, s[1], median, s[m], nv, peak / 1024)
        if (rule == "") print line
        else if (s[1] > rule + 0) print line
      }
    }' | sort -k3,3nr | {
      if [ -z "$RULE" ]; then
        printf '%-46s %4s %8s %8s %8s %4s %8s\n' job runs min median max nov "rss GB"
      else
        printf '# fast-tier jobs whose time alone (the minimum of the last %s runs) exceeds %s s\n' "$LAST" "$RULE"
        printf '%-46s %4s %8s %8s %8s %4s %8s\n' job runs min median max nov "rss GB"
      fi
      cat
    }
