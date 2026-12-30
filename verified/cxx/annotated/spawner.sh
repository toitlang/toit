# Copyright (C) 2026 Toit contributors.
#
# The job spawner of run.sh (sourced; spawner-self-test.sh sources it too).
# The caller sets JOBS (the run's job directory, with a `waiting`
# subdirectory: mem_acquire and mc_slot_acquire put a file there while a
# job waits), MAXJOBS, njobs=0, pids=() and failures.
#
# Every job writes its own record when it ends: $JOBS/N.record, its exit
# status (`exit=S`) and how many verdict lines it printed (`verdicts=K`),
# written to a temporary file and renamed, so that a record is either
# complete or absent. Each model-checker job (mc_select) and VeriFast entry
# (entry_run) the job selects is appended to $JOBS/N.expect (job_expect),
# before it runs. The job's output is $JOBS/N.log and its command line
# $JOBS/N.cmd. The result of a job is taken from its record, never from
# `wait`: bash forgets the saved status of a job that has ended as soon as
# it forks a new child that gets the same PID (on a busy machine the PIDs
# wrap around, and run.sh forks several children a second while it
# throttles), and `wait PID` then fails with 127, "pid PID is not a child
# of this shell", although the job ended normally (README, "The job
# spawner").

# spawn COMMAND...: runs COMMAND as job number $njobs in the background,
# once fewer than MAXJOBS jobs run (a job waiting for model-checker memory
# does not count) and fewer than MAXJOBS wait.
spawn() {
  local running waiting delay=0.01
  while :; do
    running=$(jobs -rp | wc -l)
    waiting=$(find "$JOBS/waiting" -type f | wc -l)
    (( running - waiting < MAXJOBS && waiting < MAXJOBS )) && break
    # Most jobs of a filtered run end within milliseconds (their wrapper
    # returns at filtered_out): poll fast at first, then once a second. A
    # second's sleep each time cost a run with RUN_JOBS=1, where the job
    # just spawned still runs at the next spawn, a second for each of its
    # 1800 spawns: half an hour after its last verdict, which looked like
    # a hang (fix-hardening-dec26 round 5).
    sleep "$delay"
    case "$delay" in
      0.01) delay=0.05 ;;
      0.05) delay=0.2 ;;
      *) delay=1 ;;
    esac
  done
  printf '%q ' "$@" > "$JOBS/$njobs.cmd"
  (
    SPAWN_JOB=$njobs
    trap 'job_record $?' EXIT
    "$@"
  ) > "$JOBS/$njobs.log" 2>&1 &
  pids+=($!)
  njobs=$((njobs + 1))
}

# job_record STATUS: the job's record (its EXIT trap).
job_record() {
  local record="$JOBS/$SPAWN_JOB.record" verdicts
  verdicts=$(grep -cE '^(ok|FAIL|NOVERDICT|SKIP) ' "$JOBS/$SPAWN_JOB.log")
  printf 'exit=%d\nverdicts=%d\n' "$1" "$verdicts" > "$record.new" && mv "$record.new" "$record"
}

# job_expect NAME: this job selected the check NAME; the run fails unless a
# verdict line names it (the line's name is NAME, or NAME:PART).
job_expect() {
  [ -n "${SPAWN_JOB:-}" ] || return 0
  printf '%s\n' "$1" >> "$JOBS/$SPAWN_JOB.expect"
}

# job_settle I: waits until job I has ended (its record is there, or its
# process is gone). `wait` has waited already, unless it failed: a PID the
# shell no longer knows belongs to a job that ended, but one still a child
# of this shell (a process with that PID whose parent is this shell) is
# waited for until it is gone.
job_settle() {
  local pid="${pids[$1]}" ppid
  while [ ! -f "$JOBS/$1.record" ] && [ -e "/proc/$pid" ]; do
    ppid=$(ps -o ppid= -p "$pid" 2> /dev/null | tr -d ' ')
    [ "$ppid" = "$$" ] || break
    sleep 1
  done
}

# job_label I: a name for job I when no check names it: its function and
# first argument (the command line follows in the line).
job_label() {
  local words
  read -r -a words < "$JOBS/$1.cmd"
  printf '%s' "${words[0]:-job}${words[1]:+:${words[1]}}"
}

# job_missing I: the checks job I selected (job_expect) that no verdict line
# of its output names, one per line.
job_missing() {
  [ -f "$JOBS/$1.expect" ] || return 0
  awk -v logfile="$JOBS/$1.log" '
    BEGIN {
      while ((getline line < logfile) > 0) {
        if (line !~ /^(ok|FAIL|NOVERDICT|SKIP) /) continue
        split(line, w, " "); k = w[2]; sub(/:$/, "", k)
        have[k] = 1; p = k; sub(/:.*/, "", p); have[p] = 1
      }
    }
    !($0 in have) && !seen[$0]++' "$JOBS/$1.expect"
}

# spawn_collect: waits for the jobs in order, prints each one's output, and
# adds to `failures` what its record says (its exit status is its failure
# count, as before). A job that ended without a record, or without a verdict
# line for a check it selected, is a FAIL line naming the check (or the
# job's function when it selected none). Then the closing line: how many
# checks the jobs selected and how many of them have a verdict line, and how
# many jobs were spawned and have a record; each check must have one verdict
# line (or one per part, NAME:PART), else the run fails. Sets SPAWN_SUMMARY
# (lines KEY=VALUE for the evidence).
spawn_collect() {
  local i s log cmd label missing name unrecorded=0 n
  for i in "${!pids[@]}"; do
    log="$JOBS/$i.log"
    # Its status is the record's; `wait` may fail with 127 (above).
    wait "${pids[$i]}" 2> /dev/null
    job_settle "$i"
    cat "$log"
    cmd="$(cat "$JOBS/$i.cmd" 2> /dev/null)"
    mapfile -t missing < <(job_missing "$i")
    if [ -f "$JOBS/$i.record" ] && s=$(sed -n 's/^exit=\([0-9]*\)$/\1/p' "$JOBS/$i.record") && [ -n "$s" ]; then
      [ "$s" -ne 0 ] && failures=$((failures + s))
      if [ "$s" -ne 0 ] && ! grep -q '^FAIL' "$log"; then
        # A job that failed before printing its verdict (e.g. a missing
        # source file while preparing a harness).
        if [ ${#missing[@]} -eq 0 ]; then
          printf 'FAIL  %-40s exited with %d before a verdict (%s), see above and %s\n' "$(job_label "$i")" "$s" "$cmd" "$log"
        fi
        for name in "${missing[@]}"; do
          printf 'FAIL  %-40s exited with %d before a verdict (%s), see above and %s\n' "$name" "$s" "$cmd" "$log"
        done
      else
        for name in "${missing[@]}"; do
          printf 'FAIL  %-40s no verdict line, its job exited with %d (%s), see above and %s\n' "$name" "$s" "$cmd" "$log"
          failures=$((failures + 1))
        done
      fi
    else
      # No record: the job's shell was killed, or the record could not be
      # written (a full disk). Whatever its log says, its end is unknown.
      unrecorded=$((unrecorded + 1))
      n=${#missing[@]}
      if [ "$n" -eq 0 ]; then
        printf 'FAIL  %-40s ended without a record of its exit status (%s), see above and %s\n' "$(job_label "$i")" "$cmd" "$log"
        n=1
      fi
      for name in "${missing[@]}"; do
        printf 'FAIL  %-40s no verdict: its job ended without a record of its exit status (%s), see above and %s\n' "$name" "$cmd" "$log"
      done
      failures=$((failures + n))
    fi
  done
  # The run as a whole: every selected check once.
  local summary
  summary=$(cat "$JOBS"/[0-9]*.expect 2> /dev/null | awk -v jobs="$JOBS" -v spawned="$njobs" -v unrecorded="$unrecorded" '
    { if (!($0 in want)) { want[$0] = 1; n++ } }
    END {
      cmd = "cat \"" jobs "\"/[0-9]*.log 2> /dev/null"
      while ((cmd | getline line) > 0) {
        if (line !~ /^(ok|FAIL|NOVERDICT|SKIP) /) continue
        split(line, w, " "); k = w[2]; sub(/:$/, "", k)
        p = k; sub(/:.*/, "", p)
        if (!(p in want)) continue
        have[p] = 1; count[k]++
      }
      close(cmd)
      for (e in want) if (e in have) v++
      for (k in count) if (count[k] > 1) { d++; printf "FAIL  %-40s %d verdict lines (one expected: the same check selected twice?)\n", k, count[k] }
      printf "spawned_jobs=%d\njobs_without_record=%d\njobs_expected=%d\njobs_with_verdict=%d\njobs_without_verdict=%d\njobs_duplicate_verdicts=%d\n", spawned, unrecorded, n, v, n - v, d
    }')
  grep '^FAIL' <<< "$summary"
  SPAWN_SUMMARY=$(grep -v '^FAIL' <<< "$summary")
  local expected with without dups
  expected=$(sed -n 's/^jobs_expected=//p' <<< "$SPAWN_SUMMARY")
  with=$(sed -n 's/^jobs_with_verdict=//p' <<< "$SPAWN_SUMMARY")
  without=$(sed -n 's/^jobs_without_verdict=//p' <<< "$SPAWN_SUMMARY")
  dups=$(sed -n 's/^jobs_duplicate_verdicts=//p' <<< "$SPAWN_SUMMARY")
  # (The checks without a verdict line are counted above, per job.)
  failures=$((failures + dups))
  printf 'jobs: %d jobs expected, %d verdicts; %d jobs spawned, %d records' "$expected" "$with" "$njobs" "$((njobs - unrecorded))"
  if [ "$without" -gt 0 ] || [ "$dups" -gt 0 ] || [ "$unrecorded" -gt 0 ]; then
    printf ' (FAILED: %d checks without a verdict line, %d with more than one, %d jobs without a record)' "$without" "$dups" "$unrecorded"
  fi
  echo
}
