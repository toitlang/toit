#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# The slow tier of the model-checker jobs for one word width, as one
# command with a summary: runs `run.sh --slow ABI` (every slow job of that
# width, through the machine-wide memory queue, README "Two tiers"), then
# prints this run's row of every job from the slow tier's timing table
# ($ACXX_WORK/logs/model-check-slow.tsv): verdict, wall time, peak memory,
# cap; and the totals. The jobs listed by `known_noverdict` in
# model-check-jobs.sh are reported as NOVERDICT without running (all of
# them are LP64 today).
#
# Usage: slow-tier.sh [ILP32|LP64]   (default ILP32: the width of every device)
# Exit status: that of run.sh (0 every job has its verdict, 1 a job failed,
# 4 a job gave no verdict). The summary also goes to
# $ACXX_WORK/logs/slow-tier-ABI.txt.

set -uo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
ABI="${1:-ILP32}"
case "$ABI" in ILP32|LP64) ;; *) echo "Usage: slow-tier.sh [ILP32|LP64]" >&2; exit 2 ;; esac
# shellcheck disable=SC1091
source "$HERE/env.sh"
STATS="$ACXX_WORK/logs/model-check-slow.tsv"
start_epoch=$(date +%s)
"$HERE/run.sh" --slow "/$ABI" > "$ACXX_WORK/logs/slow-tier-$ABI.log"
status=$?
wall=$(($(date +%s) - start_epoch))
grep -E '^(FAIL|NOVERDICT) ' "$ACXX_WORK/logs/slow-tier-$ABI.log"
{
  echo "slow tier, $ABI: run.sh --slow /$ABI, exit status $status, $((wall / 60)) min $((wall % 60)) s wall"
  echo "commit $(git -C "$REPO_ROOT" rev-parse --short HEAD 2> /dev/null)"
  printf '%-44s %-10s %8s %10s %10s %7s\n' job verdict seconds "rss GB" "virt GB" "cap GB"
  # The verdicts are run.sh's lines (a mutant's expected violation is an
  # `ok`); time and memory are this run's rows of the table (dated at or
  # after its start).
  awk -F'\t' -v start="$(date -d "@$start_epoch" -Is)" -v abi="/$ABI" '
    FNR == NR {
      split($0, w, " ")
      if (w[1] == "ok" || w[1] == "FAIL" || w[1] == "NOVERDICT") { verdict[w[2]] = w[1]; known[w[2]] = ($0 ~ / known: /) }
      next
    }
    FNR > 1 && $2 == "slow" && $9 >= start && index($1, abi) > 0 && $3 != "known-noverdict" {
      secs[$1] = $4; rss[$1] = $5; vm[$1] = $6; cap[$1] = $7
    }
    END {
      n = 0
      for (j in verdict) {
        if (known[j]) line = sprintf("%-44s %-10s %8s %10s %10s %7s", j, "NOVERDICT", "-", "-", "-", "known")
        else line = sprintf("%-44s %-10s %8d %10.1f %10.1f %7.1f", j, verdict[j], secs[j], rss[j] / 1024, vm[j] / 1024, cap[j] / 1024)
        print line | "sort"
        n++; v[verdict[j]]++; total += secs[j]; if (rss[j] > peak) peak = rss[j]
      }
      close("sort")
      printf "jobs %d: ok %d, FAIL %d, NOVERDICT %d; job time %d s (summed), largest resident peak %.1f GB\n", n, v["ok"], v["FAIL"], v["NOVERDICT"], total, peak / 1024
    }' "$ACXX_WORK/logs/slow-tier-$ABI.log" "$STATS"
  tail -1 "$ACXX_WORK/logs/slow-tier-$ABI.log"
} | tee "$ACXX_WORK/logs/slow-tier-$ABI.txt"
exit $status
