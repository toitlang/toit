# Copyright (C) 2026 Toit contributors.
#
# The machine-wide memory pool of the model-checker jobs (sourced by
# run.sh; pool-self-test.sh sources it too; README, "The job spawner").
# The caller sets MC_BUDGET_MB, MC_MEMFILE, TIER (fast, slow or
# slow-mutants), JOBS (with a `waiting` subdirectory), gb_to_mb, and opens
# file descriptor 7 for the waiting messages.
#
# Reserve and give back MB of the machine-wide budget. The reservations are
# lines `PID MB` in $MC_MEMFILE; those of dead processes no longer count.
# Jobs waiting for memory queue first come, first served within their
# tier, so a large job is not starved by smaller ones that keep fitting:
# fast jobs in $MC_MEMFILE.queue, slow jobs in $MC_MEMFILE.slow-queue (lines
# `PID`). $MC_MEMFILE.slow lists the slow jobs that hold memory,
# $MC_MEMFILE.slow-need the waiting slow jobs' needs (lines `PID MB`). (The
# first version had only the first two files, in these formats; it still
# works beside this one, its jobs counting as fast. The formats stay as
# they are: run.sh copies of other checkouts read them, and a line with an
# extra column would be a dead process to them. Those copies do not know
# the floor: their slow jobs wait for an empty fast queue.) The tiers do
# not wait for each other the same way, so a slow-tier run of one checkout
# cannot stall the gate of another, and the gates cannot starve a slow run:
#   - a fast job waits for earlier fast jobs and for room in the budget,
#     less the slow floor's reserve;
#   - the slow floor (RUN_SLOW_FLOOR, 12 GB, at most the slow budget): the
#     slow job at the head of its queue runs even while fast jobs wait when
#     the slow jobs then hold at most the floor, or it is the only one and
#     at most the slow budget ("within the floor"), and the total fits; and
#     while it waits, the fast jobs leave its need free (the reserve; a
#     fast job still runs when nothing holds memory: no deadlock). Until
#     2026-12-20 a slow job waited while any fast job waited: the gates and
#     fast tiers of other checkouts kept that queue non-empty for 12 hours
#     and a slow run hardly advanced;
#   - beyond the floor, a slow job also waits while any fast job waits (and
#     no reserve keeps room for it: the fast jobs would wait for it and it
#     for them), and the slow jobs together hold at most RUN_SLOW_BUDGET
#     (the budget less 16 GB), so the fast tier always has 16 GB. A slow
#     job larger than that runs when no other slow job holds memory and no
#     fast job waits.
# A job larger than the whole budget runs when nothing else holds any.
MC_SLOW_BUDGET_MB=$(gb_to_mb "${RUN_SLOW_BUDGET:-$(awk -v b="${RUN_MEM_BUDGET:-40}" 'BEGIN {print (b > 32 ? b - 16 : b / 2)}')}")
MC_SLOW_FLOOR_MB=$(gb_to_mb "${RUN_SLOW_FLOOR:-12}")
(( MC_SLOW_FLOOR_MB > MC_SLOW_BUDGET_MB )) && MC_SLOW_FLOOR_MB=$MC_SLOW_BUDGET_MB
# pool_live PID: PID runs the same interpreter binary as this shell. A job
# holds and waits as a bash subshell of run.sh, so a line whose PID another
# program has (a process of the last boot whose PID a new one got: after
# the reboot of 2026-12-19 the files listed dead jobs) no longer counts.
# Not by the name (/proc/PID/comm is cut at 15 characters and is the
# script's name for a script run through its shebang: a job shell would
# read as dead and its memory not count) and without a fork. A shell that
# got such a PID still counts until it ends (the files keep the PID only),
# and so does a dead PID that no process has. A job shell under another
# bash binary than this one (none today: every copy starts with
# `#!/usr/bin/env bash`) would read as dead: its memory would not count.
pool_live() {
  [ -n "$1" ] && [ "/proc/$1/exe" -ef "/proc/$$/exe" ]
}
# live_pids FILE: the PIDs in FILE whose process still runs, in order (and
# FILE rewritten with only those).
live_pids() {
  local pid live=()
  if [ -f "$1" ]; then
    while read -r pid; do
      pool_live "$pid" && live+=("$pid")
    done < "$1"
  fi
  printf '%s\n' "${live[@]}" | grep . > "$1"
  cat "$1"
}
# slow_needs PID...: the need (MB) of the first PID, the head of the slow
# queue, if $MC_MEMFILE.slow-need lists it (and the file rewritten with
# the lines of the PIDs given only).
slow_needs() {
  local f="$MC_MEMFILE.slow-need" pid mb head="${1:-}" out="" kept=()
  local -A queued=()
  for pid in "$@"; do [ -n "$pid" ] && queued[$pid]=1; done
  if [ -f "$f" ]; then
    while read -r pid mb; do
      [ -n "$pid" ] && [ -n "${queued[$pid]:-}" ] || continue
      kept+=("$pid $mb")
      [ "$pid" = "$head" ] && out=$mb
    done < "$f"
  fi
  printf '%s\n' "${kept[@]}" | grep . > "$f"
  echo "$out"
}
# within_floor MB: a slow job of MB may start while fast jobs wait (the
# caller's slow_used: what the slow jobs hold).
within_floor() {
  (( slow_used + $1 <= MC_SLOW_FLOOR_MB || (slow_used == 0 && $1 <= MC_SLOW_BUDGET_MB) ))
}
mem_acquire() {
  local need="$1" name="$2" used slow_used pid mb lines ok waited=0 said=-1 own_queue me="$BASHPID"
  local reserve why head_need
  local fast_queue=() slow_queue=() slow_holders=()
  local -A slow_pids=()
  own_queue="$MC_MEMFILE.queue"
  [ "$TIER" != fast ] && own_queue="$MC_MEMFILE.slow-queue"
  exec 8>> "$MC_MEMFILE.lock"
  flock 8
  echo "$me" >> "$own_queue"
  exec 8>&-
  while :; do
    exec 8>> "$MC_MEMFILE.lock"
    flock 8
    mapfile -t fast_queue < <(live_pids "$MC_MEMFILE.queue")
    mapfile -t slow_queue < <(live_pids "$MC_MEMFILE.slow-queue")
    mapfile -t slow_holders < <(live_pids "$MC_MEMFILE.slow")
    # (Rejoin the queue if an older run.sh dropped the line, or a full disk
    # did: live_pids rewrites the files, and a failed write empties one.
    # A slow job not in its queue waited for ever: the weekly run of
    # 2026-12-15, README "The job spawner".)
    if [ "$TIER" = fast ] && ! printf '%s\n' "${fast_queue[@]}" | grep -qx "$me"; then
      echo "$me" >> "$MC_MEMFILE.queue"
      fast_queue+=("$me")
    elif [ "$TIER" != fast ] && ! printf '%s\n' "${slow_queue[@]}" | grep -qx "$me"; then
      echo "$me" >> "$MC_MEMFILE.slow-queue"
      slow_queue+=("$me")
    fi
    slow_pids=()
    for pid in "${slow_holders[@]}"; do slow_pids[$pid]=1; done
    lines=()
    used=0
    slow_used=0
    if [ -f "$MC_MEMFILE" ]; then
      while read -r pid mb; do
        pool_live "$pid" || continue
        lines+=("$pid $mb")
        used=$((used + mb))
        [ -n "${slow_pids[$pid]:-}" ] && slow_used=$((slow_used + mb))
      done < "$MC_MEMFILE"
    fi
    # The slow jobs' needs ($MC_MEMFILE.slow-need, lines `PID MB`, a file
    # the older run.sh copies do not know: their slow jobs get no reserve).
    [ "$TIER" != fast ] && ! grep -q "^$me " "$MC_MEMFILE.slow-need" 2> /dev/null && echo "$me $need" >> "$MC_MEMFILE.slow-need"
    head_need=$(slow_needs "${slow_queue[@]}")
    # The floor's reserve: the need of the slow job at the head of its
    # queue when the floor admits it (within_floor), so that the fast jobs
    # leave it room. None for a head that waits for the fast queue anyway:
    # the fast jobs would wait for it and it for them.
    reserve=0
    [ -n "$head_need" ] && within_floor "$head_need" && reserve=$head_need
    ok=0
    if [ "$TIER" = fast ]; then
      if [ "${fast_queue[0]:-}" != "$me" ]; then
        why="an earlier fast job (${fast_queue[0]:-?})"
      elif (( used == 0 || used + need <= MC_BUDGET_MB - reserve )); then
        ok=1
      elif (( used + need <= MC_BUDGET_MB )); then
        why="the slow floor's reserve: $reserve MB for the slow job ${slow_queue[0]}"
      else
        why="the budget"
      fi
    elif [ "${slow_queue[0]:-}" != "$me" ]; then
      why="an earlier slow job (${slow_queue[0]:-?})"
    elif (( used != 0 && used + need > MC_BUDGET_MB )); then
      why="the budget"
    elif within_floor "$need"; then
      # Within the slow floor: also while fast jobs wait.
      ok=1
    elif [ ${#fast_queue[@]} -ne 0 ]; then
      why="the waiting fast jobs (it is beyond the slow floor of $MC_SLOW_FLOOR_MB MB)"
    elif (( slow_used == 0 || slow_used + need <= MC_SLOW_BUDGET_MB )); then
      ok=1
    else
      why="the slow budget"
    fi
    if (( ok )); then
      rm -f "$JOBS/waiting/$me"
      lines+=("$BASHPID $need")
      printf '%s\n' "${lines[@]}" > "$MC_MEMFILE"
      grep -vx "$me" "$own_queue" > "$own_queue.new"
      mv "$own_queue.new" "$own_queue"
      if [ "$TIER" != fast ]; then
        grep -v "^$me " "$MC_MEMFILE.slow-need" > "$MC_MEMFILE.slow-need.new"
        mv "$MC_MEMFILE.slow-need.new" "$MC_MEMFILE.slow-need"
      fi
      [ "$TIER" != fast ] && echo "$me" >> "$MC_MEMFILE.slow"
      exec 8>&-
      (( said >= 0 )) && printf '%s  %-40s got its %d MB after %d s\n' "$(date +%T)" "$name" "$need" "$waited" >&7
      return 0
    fi
    exec 8>&-
    # Waiting: no longer counted as a running job (spawn).
    : > "$JOBS/waiting/$me"
    # After 30 s, say what it waits for (on run.sh's stderr), then every
    # 10 minutes.
    if (( waited >= 30 && (said < 0 || waited - said >= 600) )); then
      printf '%s  %-40s waits for %d MB of model-checker memory (held back by %s): %d of %d MB held (%d by slow-tier jobs, at most %d, floor %d); waiting: %d fast, %d slow jobs (%s)\n' \
        "$(date +%T)" "$name" "$need" "$why" "$used" "$MC_BUDGET_MB" "$slow_used" "$MC_SLOW_BUDGET_MB" "$MC_SLOW_FLOOR_MB" \
        "${#fast_queue[@]}" "${#slow_queue[@]}" "$MC_MEMFILE" >&7
      said=$waited
    fi
    # (MC_POOL_POLL: pool-self-test.sh polls faster; each poll counts as 3 s.)
    sleep "${MC_POOL_POLL:-3}"
    waited=$((waited + 3))
  done
}
mem_release() {
  exec 8>> "$MC_MEMFILE.lock"
  flock 8
  if [ -f "$MC_MEMFILE" ]; then
    grep -v "^$BASHPID " "$MC_MEMFILE" > "$MC_MEMFILE.new"
    mv "$MC_MEMFILE.new" "$MC_MEMFILE"
  fi
  if [ -f "$MC_MEMFILE.slow" ]; then
    grep -vx "$BASHPID" "$MC_MEMFILE.slow" > "$MC_MEMFILE.slow.new"
    mv "$MC_MEMFILE.slow.new" "$MC_MEMFILE.slow"
  fi
  exec 8>&-
}
